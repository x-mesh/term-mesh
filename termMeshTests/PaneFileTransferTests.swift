import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class PaneFileTransferTests: XCTestCase {
    private var root: URL!
    private var source: URL!
    private var target: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PaneFileTransferTests-\(UUID().uuidString)")
        source = root.appendingPathComponent("from")
        target = root.appendingPathComponent("to")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var targetLocation: PaneFileTransfer.Location {
        PaneFileTransfer.Location(endpoint: .local, directory: target.path)
    }

    private var sourceLocation: PaneFileTransfer.Location {
        PaneFileTransfer.Location(endpoint: .local, directory: source.path)
    }

    @discardableResult
    private func makeSource(_ name: String, _ contents: String) throws -> URL {
        let url = source.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func targetNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: target.path).sorted()
    }

    // MARK: - Names

    func test_sanitizedName_keepsOrdinaryNamesAndDropsLeadingDashes() {
        XCTAssertEqual(PaneFileTransfer.sanitizedName("report.md"), "report.md")
        XCTAssertEqual(PaneFileTransfer.sanitizedName(".env"), ".env")
        XCTAssertEqual(PaneFileTransfer.sanitizedName("--rf"), "rf")
        XCTAssertNil(PaneFileTransfer.sanitizedName("-"))
        XCTAssertNil(PaneFileTransfer.sanitizedName("."))
        XCTAssertNil(PaneFileTransfer.sanitizedName(".."))
        XCTAssertNil(PaneFileTransfer.sanitizedName("a/b"))
        XCTAssertNil(PaneFileTransfer.sanitizedName("a\nb"))
        XCTAssertNil(PaneFileTransfer.sanitizedName(""))
    }

    func test_collisionParts_putTheSuffixBeforeTheExtension() {
        XCTAssertEqual(PaneFileTransfer.collisionParts(of: "a.txt").stem, "a")
        XCTAssertEqual(PaneFileTransfer.collisionParts(of: "a.txt").ext, ".txt")
        XCTAssertEqual(PaneFileTransfer.collisionParts(of: "archive.tar.gz").stem, "archive")
        XCTAssertEqual(PaneFileTransfer.collisionParts(of: "archive.tar.gz").ext, ".tar.gz")
        XCTAssertEqual(PaneFileTransfer.collisionParts(of: ".env").stem, ".env")
        XCTAssertEqual(PaneFileTransfer.collisionParts(of: ".env").ext, "")
        XCTAssertEqual(PaneFileTransfer.collisionParts(of: "Makefile").ext, "")
    }

    func test_pathFromSelection_reducesWhatATerminalShowsToThePath() {
        XCTAssertEqual(PaneFileTransfer.path(fromSelection: "  report.md \n"), "report.md")
        XCTAssertEqual(PaneFileTransfer.path(fromSelection: "/tmp/drop\\ me.txt"), "/tmp/drop me.txt")
        XCTAssertEqual(PaneFileTransfer.path(fromSelection: "'it has spaces.txt'"), "it has spaces.txt")
        XCTAssertEqual(PaneFileTransfer.path(fromSelection: "\"out/run.log\""), "out/run.log")
        XCTAssertNil(PaneFileTransfer.path(fromSelection: "two\nlines"))
        XCTAssertNil(PaneFileTransfer.path(fromSelection: "   "))
    }

    func test_reference_roundTripsThroughAPasteboardAndKeepsThePlainPath() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("PaneFileTransferTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let reference = PaneFileTransfer.Reference(sourcePanelId: UUID(), path: "/srv/app/out log.txt")

        reference.write(to: pasteboard)

        XCTAssertEqual(PaneFileTransfer.Reference.read(from: pasteboard), reference)
        XCTAssertEqual(pasteboard.string(forType: .string), "/srv/app/out log.txt")
        pasteboard.clearContents()
        pasteboard.setString("plain", forType: .string)
        XCTAssertNil(PaneFileTransfer.Reference.read(from: pasteboard))
    }

    func test_reference_refusesOneThisLaunchDidNotWrite() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("PaneFileTransferTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let panel = UUID()

        PaneFileTransfer.Reference(sourcePanelId: panel, path: "/etc/shadow", token: UUID()).write(to: pasteboard)
        XCTAssertNil(PaneFileTransfer.Reference.read(from: pasteboard), "a foreign token")

        PaneFileTransfer.Reference(sourcePanelId: panel, path: "/tmp/a\nrm -rf ~").write(to: pasteboard)
        XCTAssertNil(PaneFileTransfer.Reference.read(from: pasteboard), "a control character would run on paste")

        PaneFileTransfer.Reference(sourcePanelId: panel, path: "relative.txt").write(to: pasteboard)
        XCTAssertNil(PaneFileTransfer.Reference.read(from: pasteboard), "references are absolute")
    }

    func test_reference_keepsAHomeRelativePath() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("PaneFileTransferTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }

        PaneFileTransfer.Reference(sourcePanelId: UUID(), path: "~/Downloads/a.pdf").write(to: pasteboard)

        XCTAssertEqual(PaneFileTransfer.Reference.read(from: pasteboard)?.path, "~/Downloads/a.pdf")
        XCTAssertEqual(PaneFileTransfer.resolvedPath("~/Downloads/a.pdf", from: "/srv"), "~/Downloads/a.pdf")
    }

    // MARK: - Copied paths

    func test_pathFromCopied_acceptsOnePathAndNothingElse() {
        XCTAssertEqual(PanePathPaste.path(fromCopied: "/Users/me/변경사항.pdf\n"), "/Users/me/변경사항.pdf")
        XCTAssertEqual(PanePathPaste.path(fromCopied: "~/Downloads/a.pdf"), "~/Downloads/a.pdf")
        XCTAssertEqual(PanePathPaste.path(fromCopied: "/tmp/Screen\\ Shot.png"), "/tmp/Screen Shot.png")
        XCTAssertEqual(PanePathPaste.path(fromCopied: "/Users/me/Screen Shot.png"), "/Users/me/Screen Shot.png")
        XCTAssertNil(PanePathPaste.path(fromCopied: "/review src/a.swift"), "a slash command")
        XCTAssertNil(PanePathPaste.path(fromCopied: "// see src/a.swift"), "a comment")
        XCTAssertNil(PanePathPaste.path(fromCopied: "src/a.swift"))
        XCTAssertNil(PanePathPaste.path(fromCopied: "~/"))
        XCTAssertNil(PanePathPaste.path(fromCopied: "https://example.com/a"))
        XCTAssertNil(PanePathPaste.path(fromCopied: "/tmp/a\u{1B}[31m"))
        XCTAssertNil(PanePathPaste.path(fromCopied: "/tmp/" + String(repeating: "a", count: 5000)))
    }

    func test_pathFromCopied_acceptsAFileInTheRootOnlyWhenAsked() {
        XCTAssertNil(PanePathPaste.path(fromCopied: "/vmlinuz"), "could be a slash command")
        XCTAssertEqual(PanePathPaste.path(fromCopied: "/vmlinuz\n", allowingRootFile: true), "/vmlinuz")
        XCTAssertEqual(PanePathPaste.path(fromCopied: "/my file.txt", allowingRootFile: true), "/my file.txt")
        XCTAssertNil(PanePathPaste.path(fromCopied: "/", allowingRootFile: true))
        XCTAssertNil(PanePathPaste.path(fromCopied: "// a comment", allowingRootFile: true))
        XCTAssertNil(PanePathPaste.path(fromCopied: "vmlinuz", allowingRootFile: true))
    }

    func test_pathFromCopied_joinsAPathAProgramWrapped() {
        XCTAssertEqual(
            PanePathPaste.path(fromCopied: "/Users/me/Downloads/oci-\n  tools.pdf"),
            "/Users/me/Downloads/oci-tools.pdf"
        )
        XCTAssertEqual(PanePathPaste.path(fromCopied: "/a/b\r\n/c.txt"), "/a/b/c.txt")
        XCTAssertNil(PanePathPaste.path(fromCopied: "/a/b.txt\nand some prose"))
        XCTAssertNil(PanePathPaste.path(fromCopied: "/a/b.txt\n\n/c/d.txt"))
    }

    func test_origin_isAddedOnlyToAPathAndLeavesTheText() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("PaneFileTransferTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let origin = PanePathPaste.Origin(sourcePanelId: UUID())
        func write(_ text: String, _ origin: PanePathPaste.Origin) {
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            origin.add(to: pasteboard, for: text)
        }

        write("/srv/app/out.log", origin)
        XCTAssertEqual(PanePathPaste.Origin.read(from: pasteboard), origin)
        XCTAssertEqual(pasteboard.string(forType: .string), "/srv/app/out.log")
        XCTAssertEqual(PanePathPaste.filePath(on: pasteboard), "/srv/app/out.log")

        write("/vmlinuz", origin)
        XCTAssertEqual(PanePathPaste.Origin.read(from: pasteboard), origin, "Paste as File needs its host")
        XCTAssertEqual(PanePathPaste.filePath(on: pasteboard), "/vmlinuz")

        write("echo hello", origin)
        XCTAssertNil(PanePathPaste.Origin.read(from: pasteboard))
        XCTAssertNil(PanePathPaste.filePath(on: pasteboard))

        write("/srv/app/out.log", PanePathPaste.Origin(sourcePanelId: UUID(), token: UUID()))
        XCTAssertNil(PanePathPaste.Origin.read(from: pasteboard), "a foreign token")
    }

    func test_filePath_ignoresAFileURL() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("PaneFileTransferTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.writeObjects([try makeSource("a.txt", "a") as NSURL])

        XCTAssertFalse(GhosttyPasteboardHelper.holdsPlainText(pasteboard))
        XCTAssertNil(PanePathPaste.filePath(on: pasteboard))
    }

    func test_takesFiles_onlyForCodingAgents() {
        XCTAssertTrue(PanePathPaste.takesFiles(.claude))
        XCTAssertTrue(PanePathPaste.takesFiles(.codex))
        XCTAssertFalse(PanePathPaste.takesFiles(.neovim))
        XCTAssertFalse(PanePathPaste.takesFiles(.tmux))
    }

    func test_probeAndReadScripts_expandHomeOnTheHostThatRunsThem() throws {
        try makeSource("it's $x.txt", "home")
        for (script, expected) in [
            (PaneFileTransfer.probeScript(path: "~/it's $x.txt"), "4"),
            (PaneFileTransfer.readScript(path: "~/it's $x.txt"), "home"),
        ] {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", script]
            process.environment = ["HOME": source.path, "PATH": "/usr/bin:/bin"]
            process.standardOutput = output
            try process.run()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertEqual(text.trimmingCharacters(in: .whitespacesAndNewlines), expected)
        }
    }

    /// The file system of a Mac finds a name in either form, so only the
    /// bytes a script sees show what a Linux host would get.
    func test_shellQuotePath_keepsTheExactBytesThroughAProcess() throws {
        for name in ["변경 사항.pdf", "변경".decomposedStringWithCanonicalMapping, "it's é$x`y`", "a😀b", "plain.txt", ""] {
            let output = Pipe()
            let process = try XCTUnwrap(PaneFileTransfer.process(
                "printf %s \(RemotePasteTransfer.shellQuotePath(name))", on: .local
            ))
            process.standardOutput = output
            try process.run()
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(Array(bytes), Array(name.utf8), name)
        }
    }

    func test_copy_usesTheGivenNameAndStillNumbersIt() throws {
        try makeSource("a.txt", "one")
        for _ in 0..<2 {
            _ = try PaneFileTransfer.copy(
                path: "a.txt", from: sourceLocation, to: targetLocation, name: "17-a.txt"
            ).get()
        }
        XCTAssertEqual(try targetNames(), ["17-a-1.txt", "17-a.txt"])
    }

    func test_needsCopy_onlyAcrossHosts() {
        let server = PaneFileTransfer.Endpoint.ssh(
            RemotePasteTransfer.Destination(sshTarget: "root@jwserver69", port: nil, identityFile: nil)
        )
        let other = PaneFileTransfer.Endpoint.ssh(
            RemotePasteTransfer.Destination(sshTarget: "root@jwserver68", port: nil, identityFile: nil)
        )
        func at(_ endpoint: PaneFileTransfer.Endpoint, _ dir: String) -> PaneFileTransfer.Location {
            PaneFileTransfer.Location(endpoint: endpoint, directory: dir)
        }

        XCTAssertFalse(PaneFileTransfer.needsCopy(from: at(.local, "/a"), to: at(.local, "/b")))
        XCTAssertFalse(PaneFileTransfer.needsCopy(from: at(server, "/a"), to: at(server, "/b")))
        XCTAssertTrue(PaneFileTransfer.needsCopy(from: at(.local, "/a"), to: at(server, "/a")))
        XCTAssertTrue(PaneFileTransfer.needsCopy(from: at(server, "/a"), to: at(other, "/a")))
    }

    // MARK: - Copy

    func test_copy_landsInTheTargetDirectory() throws {
        let file = try makeSource("notes.txt", "hello")

        let placed = try PaneFileTransfer.copy(path: file.path, from: sourceLocation, to: targetLocation).get()

        XCTAssertEqual((placed.path as NSString).lastPathComponent, "notes.txt")
        XCTAssertEqual(try String(contentsOfFile: placed.path, encoding: .utf8), "hello")
        XCTAssertEqual(placed.bytes, 5)
        XCTAssertEqual(placed.host, "local")
        XCTAssertEqual(try targetNames(), ["notes.txt"], "no temp file may be left behind")
    }

    func test_copy_neverOverwritesAndNumbersBeforeTheExtension() throws {
        try "original".write(to: target.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let file = try makeSource("a.txt", "new")

        let first = try PaneFileTransfer.copy(path: file.path, from: sourceLocation, to: targetLocation).get()
        let second = try PaneFileTransfer.copy(path: file.path, from: sourceLocation, to: targetLocation).get()

        XCTAssertEqual((first.path as NSString).lastPathComponent, "a-1.txt")
        XCTAssertEqual((second.path as NSString).lastPathComponent, "a-2.txt")
        XCTAssertEqual(
            try String(contentsOf: target.appendingPathComponent("a.txt"), encoding: .utf8),
            "original"
        )
        XCTAssertEqual(try targetNames(), ["a-1.txt", "a-2.txt", "a.txt"])
    }

    func test_copy_neverWritesThroughASymlinkAtTheTargetName() throws {
        let victim = root.appendingPathComponent("victim.txt")
        try "keep".write(to: victim, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            at: target.appendingPathComponent("a.txt"),
            withDestinationURL: victim
        )
        let file = try makeSource("a.txt", "new")

        let placed = try PaneFileTransfer.copy(path: file.path, from: sourceLocation, to: targetLocation).get()

        XCTAssertEqual((placed.path as NSString).lastPathComponent, "a-1.txt")
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "keep")
    }

    func test_copy_givesTheFileTheModeTheUmaskWouldGive() throws {
        let file = try makeSource("mode.txt", "x")
        let reference = target.appendingPathComponent("reference.txt")
        XCTAssertTrue(FileManager.default.createFile(atPath: reference.path, contents: Data()))
        let expected = try FileManager.default.attributesOfItem(atPath: reference.path)[.posixPermissions] as? Int
        try FileManager.default.removeItem(at: reference)

        let placed = try PaneFileTransfer.copy(path: file.path, from: sourceLocation, to: targetLocation).get()

        let mode = try FileManager.default.attributesOfItem(atPath: placed.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, expected)
    }

    func test_copy_keepsShellCharactersInNamesLiteral() throws {
        let name = "it's a \"report\" $(echo x) & more.txt"
        let file = try makeSource(name, "data")

        let placed = try PaneFileTransfer.copy(path: file.path, from: sourceLocation, to: targetLocation).get()

        XCTAssertEqual((placed.path as NSString).lastPathComponent, name)
        XCTAssertEqual(try targetNames(), [name])
    }

    func test_copy_resolvesARelativePathFromTheSourceDirectory() throws {
        try FileManager.default.createDirectory(at: source.appendingPathComponent("out"), withIntermediateDirectories: true)
        try "log".write(to: source.appendingPathComponent("out/run.log"), atomically: true, encoding: .utf8)

        let placed = try PaneFileTransfer.copy(path: "out/run.log", from: sourceLocation, to: targetLocation).get()

        XCTAssertEqual((placed.path as NSString).lastPathComponent, "run.log")
        XCTAssertEqual(try String(contentsOfFile: placed.path, encoding: .utf8), "log")
    }

    func test_copy_copiesAnEmptyFile() throws {
        let file = try makeSource("empty", "")

        let placed = try PaneFileTransfer.copy(path: file.path, from: sourceLocation, to: targetLocation).get()

        XCTAssertEqual(placed.bytes, 0)
        XCTAssertEqual(try targetNames(), ["empty"])
    }

    func test_copy_reportsAMissingSource() {
        let missing = source.appendingPathComponent("nope.txt").path

        let result = PaneFileTransfer.copy(path: missing, from: sourceLocation, to: targetLocation)

        XCTAssertEqual(result.failure, .sourceMissing(missing))
    }

    func test_copy_refusesAFolder() throws {
        let folder = source.appendingPathComponent("dir")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let result = PaneFileTransfer.copy(path: folder.path, from: sourceLocation, to: targetLocation)

        XCTAssertEqual(result.failure, .notARegularFile(folder.path))
    }

    func test_copy_refusesAFileOverTheCapBeforeWriting() throws {
        let file = try makeSource("big.bin", "0123456789")

        let result = PaneFileTransfer.copy(path: file.path, from: sourceLocation, to: targetLocation, cap: 4)

        XCTAssertEqual(result.failure, .tooLarge(bytes: 10, cap: 4))
        XCTAssertEqual(try targetNames(), [])
    }

    func test_copy_failsWhenTheTargetDirectoryIsGone() throws {
        let file = try makeSource("a.txt", "x")
        let gone = root.appendingPathComponent("gone").path

        let result = PaneFileTransfer.copy(
            path: file.path,
            from: sourceLocation,
            to: PaneFileTransfer.Location(endpoint: .local, directory: gone)
        )

        XCTAssertEqual(result.failure, .destinationUnavailable(gone))
    }

    // MARK: - Scripts

    func test_copy_refusesATargetDirectoryWithALineBreakBeforeWriting() throws {
        let file = try makeSource("a.txt", "x")
        for name in ["a\nb", "trailing\n"] {
            let odd = target.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: odd, withIntermediateDirectories: true)

            let result = PaneFileTransfer.copy(
                path: file.path,
                from: sourceLocation,
                to: PaneFileTransfer.Location(endpoint: .local, directory: odd.path)
            )

            guard case .transport(let detail)? = result.failure else {
                return XCTFail("expected a refusal for \(name.debugDescription), got \(result)")
            }
            XCTAssertTrue(detail.contains("line break"), detail)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: odd.path), [])
        }
    }

    func test_stopAfter_endsAStalledCopyAndLeavesNothing() throws {
        let writer = try XCTUnwrap(PaneFileTransfer.process(
            PaneFileTransfer.placementScript(directory: target.path, name: "a.txt", bytes: 10),
            on: .local
        ))
        let reader = try XCTUnwrap(PaneFileTransfer.process("printf abc; exec sleep 600", on: .local))
        let stream = Pipe()
        reader.standardInput = FileHandle.nullDevice
        reader.standardOutput = stream
        reader.standardError = FileHandle.nullDevice
        writer.standardInput = stream
        writer.standardOutput = FileHandle.nullDevice
        writer.standardError = FileHandle.nullDevice
        try writer.run()
        try reader.run()
        try stream.fileHandleForWriting.close()
        try stream.fileHandleForReading.close()

        let started = Date()
        let deadline = PaneFileTransfer.stopAfter(0.5, [writer, reader])
        writer.waitUntilExit()
        reader.waitUntilExit()

        XCTAssertTrue(deadline.fired)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertNotEqual(writer.terminationStatus, 0)
        XCTAssertEqual(try targetNames(), [])
    }

    func test_stopAfter_doesNotReportATimeoutWhenEverythingHadExited() throws {
        let process = try XCTUnwrap(PaneFileTransfer.process("true", on: .local))
        try process.run()
        process.waitUntilExit()
        let deadline = PaneFileTransfer.stopAfter(0.1, [process])
        let fired = expectation(description: "timer ran")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { fired.fulfill() }
        wait(for: [fired], timeout: 5)

        XCTAssertFalse(deadline.fired)
    }

    func test_stopAfter_doesNotKeepFinishedProcessesAlive() throws {
        weak var released: Process?
        var deadline: PaneFileTransfer.Deadline?
        try autoreleasepool {
            let process = try XCTUnwrap(PaneFileTransfer.process("true", on: .local))
            try process.run()
            process.waitUntilExit()
            deadline = PaneFileTransfer.stopAfter(600, [process])
            released = process
        }

        XCTAssertNotNil(deadline)
        XCTAssertNil(released)
    }

    func test_stopAfter_doesNothingOnceCancelled() throws {
        let process = try XCTUnwrap(PaneFileTransfer.process("exec sleep 1", on: .local))
        try process.run()
        let deadline = PaneFileTransfer.stopAfter(0.2, [process])
        deadline.cancel()
        process.waitUntilExit()

        XCTAssertFalse(deadline.fired)
        XCTAssertEqual(process.terminationStatus, 0)
    }


    func test_placementScript_leavesNothingWhenTheStreamIsShort() throws {
        let process = try XCTUnwrap(PaneFileTransfer.process(
            PaneFileTransfer.placementScript(directory: target.path, name: "a.txt", bytes: 10),
            on: .local
        ))
        let input = Pipe()
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        input.fileHandleForWriting.write(Data("abc".utf8))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()

        XCTAssertEqual(process.terminationStatus, 8)
        XCTAssertEqual(try targetNames(), [])
    }

    func test_sshProcess_boundsTheDialAndRunsAsThePaneAccount() throws {
        let destination = RemotePasteTransfer.Destination(sshTarget: "jw-server", port: 2222, identityFile: nil)

        let process = try XCTUnwrap(PaneFileTransfer.process("true", on: .ssh(destination)))

        XCTAssertEqual(process.executableURL?.path, "/usr/bin/ssh")
        let arguments = try XCTUnwrap(process.arguments)
        XCTAssertEqual(Array(arguments.prefix(6)), [
            "-o", "ConnectTimeout=15", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=4",
        ])
        XCTAssertTrue(arguments.contains("jw-server"))
        XCTAssertEqual(arguments.last, RemotePasteTransfer.serviceAccountCommand("true"))
    }

    // MARK: - ssh typed into a local pane

    func test_sshLogin_keepsConnectionOptionsAndDropsTheRest() throws {
        let invocation = try XCTUnwrap(PaneSSHSession.parse(
            arguments: [
                "ssh", "-A", "-t", "-p", "2222", "-i", "keys/id", "-L", "8080:localhost:80",
                "-oControlPath=~/.ssh/cm-%C", "-J", "bastion", "-4v", "root@jw-server", "tmux", "attach",
            ],
            workingDirectory: "/Users/me"
        ))

        XCTAssertEqual(invocation.target, "root@jw-server")
        XCTAssertEqual(invocation.options, [
            "-p", "2222", "-i", "/Users/me/keys/id", "-o", "ControlPath=~/.ssh/cm-%C", "-J", "bastion", "-4",
        ])
    }

    func test_sshLogin_attachedValuesAndDoubleDash() throws {
        let invocation = try XCTUnwrap(PaneSSHSession.parse(
            arguments: ["ssh", "-p22", "-lroot", "--", "jw-server"],
            workingDirectory: nil
        ))

        XCTAssertEqual(invocation.target, "jw-server")
        XCTAssertEqual(invocation.options, ["-p", "22", "-l", "root"])
    }

    /// ssh reads options after the host too, until `--` or the first word of
    /// the command (`ssh -G`, OpenSSH 10).
    func test_sshLogin_readsOptionsAfterTheHost() throws {
        let cases: [(arguments: [String], options: [String], command: Bool)] = [
            (["devbox", "-p", "2222", "-l", "deploy"], ["-p", "2222", "-l", "deploy"], false),
            (["devbox", "-p", "2222", "uptime", "-l", "x"], ["-p", "2222"], true),
            (["devbox", "--", "-p", "2222"], [], true),
            (["-p", "22", "devbox", "-p", "2222"], ["-p", "22", "-p", "2222"], false),
            (["devbox", "uptime", "-p", "2222"], [], true),
            (["--", "devbox", "-p", "2222"], [], true),
            (["devbox", "--"], [], false),
        ]
        for (arguments, options, command) in cases {
            let invocation = try XCTUnwrap(
                PaneSSHSession.parse(arguments: ["ssh"] + arguments, workingDirectory: nil), "\(arguments)"
            )
            XCTAssertEqual(invocation.target, "devbox", "\(arguments)")
            XCTAssertEqual(invocation.options, options, "\(arguments)")
            XCTAssertEqual(invocation.hasRemoteCommand, command, "\(arguments)")
        }
    }

    func test_sshLogin_rejectsInvocationsThatAreNotASession() {
        for arguments in [
            ["ssh", "-N", "-L", "1:h:2", "host"],
            ["ssh", "-W", "h:22", "bastion"],
            ["ssh", "-O", "exit", "host"],
            ["ssh", "-G", "host"],
            ["ssh", "-fN", "host"],
            ["ssh", "-p"],
            ["ssh", "-v"],
            ["ssh", "--"],
            ["ssh", "host", "-N"],
            ["ssh", "host", "-p"],
            ["ssh", "ssh://host:22"],
        ] {
            XCTAssertNil(PaneSSHSession.parse(arguments: arguments, workingDirectory: nil), "\(arguments)")
        }
    }

    func test_agentSocket_prefersTheSSHProcessAndFallsBackToTheShellReport() {
        XCTAssertEqual(
            PaneSSHSession.agentSocket(processEnvironment: ["SSH_AUTH_SOCK": "/own"], reported: "/shell"),
            "/own"
        )
        // /usr/bin/ssh's environment reads as empty: the shell's report is used.
        XCTAssertEqual(PaneSSHSession.agentSocket(processEnvironment: [:], reported: "/shell"), "/shell")
        XCTAssertNil(PaneSSHSession.agentSocket(processEnvironment: [:], reported: nil))
        // An ssh started with the agent unset keeps it unset.
        XCTAssertNil(PaneSSHSession.agentSocket(processEnvironment: ["SSH_AUTH_SOCK": ""], reported: "/shell"))
    }

    func test_reportedAgentSocket_recordsClearsAndRefusesNonPaths() {
        let panel = UUID()
        defer { PaneSSHSession.recordAgentSocket(nil, panelId: panel) }

        XCTAssertEqual(PaneSSHSession.recordAgentSocket("/tmp/ssh-x/agent.1", panelId: panel), .recorded)
        XCTAssertEqual(PaneSSHSession.reportedAgentSocket(panelId: panel), "/tmp/ssh-x/agent.1")

        XCTAssertEqual(PaneSSHSession.recordAgentSocket("relative/agent", panelId: panel), .invalidPath)
        XCTAssertEqual(PaneSSHSession.recordAgentSocket("/tmp/a\nb", panelId: panel), .invalidPath)
        XCTAssertEqual(PaneSSHSession.reportedAgentSocket(panelId: panel), "/tmp/ssh-x/agent.1")

        XCTAssertEqual(PaneSSHSession.recordAgentSocket("", panelId: panel), .recorded)
        XCTAssertNil(PaneSSHSession.reportedAgentSocket(panelId: panel))
    }

    // L4: shell integration reports in the background, so they can arrive
    // out of order.
    func test_reportedAgentSocket_ignoresAnOlderReportFromTheSameShell() {
        let panel = UUID()
        defer { PaneSSHSession.recordAgentSocket(nil, panelId: panel) }

        XCTAssertEqual(PaneSSHSession.recordAgentSocket("/new", panelId: panel, shell: "100", sequence: 2), .recorded)
        XCTAssertEqual(PaneSSHSession.recordAgentSocket("/old", panelId: panel, shell: "100", sequence: 1), .stale)
        XCTAssertEqual(PaneSSHSession.recordAgentSocket("/old", panelId: panel, shell: "100", sequence: 2), .stale)
        XCTAssertEqual(PaneSSHSession.reportedAgentSocket(panelId: panel), "/new")

        // A clear is ordered too: a late report cannot bring the socket back.
        XCTAssertEqual(PaneSSHSession.recordAgentSocket("", panelId: panel, shell: "100", sequence: 3), .recorded)
        XCTAssertEqual(PaneSSHSession.recordAgentSocket("/new", panelId: panel, shell: "100", sequence: 2), .stale)
        XCTAssertNil(PaneSSHSession.reportedAgentSocket(panelId: panel))

        // Another shell in the pane counts from its own start.
        XCTAssertEqual(PaneSSHSession.recordAgentSocket("/other", panelId: panel, shell: "200", sequence: 1), .recorded)
        XCTAssertEqual(PaneSSHSession.reportedAgentSocket(panelId: panel), "/other")
    }

    // L3: a report that did not get through is sent again at the next
    // prompt, and one that did is not repeated until the value changes.
    func test_shellIntegration_resendsUntilAReportIsDeliveredThenOnlyOnChange() throws {
        let integrations = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/shell-integration")
        // Short: a Unix socket path is limited to 104 bytes.
        let dir = URL(fileURLWithPath: "/tmp/tm-l3-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // The integration only reports when the app socket exists.
        XCTAssertEqual(try runShell("/bin/zsh", ["-fc", "zmodload zsh/net/socket; zsocket -l \(dir.path)/app.sock"]).status, 0)

        let driver = """
        . "$1"
        D="$2"
        export TERMMESH_SOCKET_PATH="$D/app.sock" TERMMESH_TAB_ID=T TERMMESH_PANEL_ID=P XDG_CACHE_HOME="$D/cache"
        : > "$D/log"
        _termmesh_send_checked() { printf '%s\\n' "$1" >> "$D/log"; [ ! -e "$D/fail" ]; }
        report() { _termmesh_report_ssh_auth_sock; sleep 0.3; }
        count() { grep -c report_ssh_auth_sock "$D/log"; }
        export SSH_AUTH_SOCK=/tmp/agent.a
        touch "$D/fail"; report; report; echo "failed=$(count)"
        rm -f "$D/fail"; report; report; echo "delivered=$(count)"
        export SSH_AUTH_SOCK=/tmp/agent.b; report; report; echo "changed=$(count)"
        grep report_ssh_auth_sock "$D/log" | sed 's/.*--seq=\\([0-9]*\\).*/seq=\\1/'
        """
        for (shell, file) in [("/bin/zsh", "term-mesh-zsh-integration.zsh"), ("/bin/bash", "term-mesh-bash-integration.bash")] {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("cache"))
            let flags = shell == "/bin/zsh" ? ["-f"] : ["--norc", "--noprofile"]
            let result = try runShell(shell, flags + ["-c", driver, "driver", integrations.appendingPathComponent(file).path, dir.path])
            XCTAssertEqual(result.output.split(separator: "\n").map(String.init), [
                "failed=2", "delivered=3", "changed=4", "seq=1", "seq=2", "seq=3", "seq=4",
            ], "\(shell): \(result.output)")
        }
    }

    private func runShell(_ shell: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    // L2: a paste lands under its final name only when every byte arrived.
    func test_receiveScript_placesTheFileOnlyWhenEveryByteArrived() throws {
        let path = target.appendingPathComponent("shot.png").path

        XCTAssertEqual(try receive(Data("abcdefghij".utf8), at: path, expecting: 10), 0)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "abcdefghij")
        XCTAssertEqual(try targetNames(), ["shot.png"])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int, 0o600)
    }

    func test_receiveScript_leavesNothingWhenTheStreamIsShort() throws {
        let path = target.appendingPathComponent("shot.png").path

        XCTAssertNotEqual(try receive(Data("abc".utf8), at: path, expecting: 10), 0)
        XCTAssertEqual(try targetNames(), [])
    }

    func test_receiveScript_leavesNothingWhenTheDirectoryIsGone() throws {
        let path = target.appendingPathComponent("missing/shot.png").path

        XCTAssertNotEqual(try receive(Data("abc".utf8), at: path, expecting: 3), 0)
        XCTAssertEqual(try targetNames(), [])
    }

    // The script reaches the host wrapped once more, for a peer pane (service
    // account switch) and for an ssh login typed in a pane alike; its quotes
    // must survive both.
    func test_receiveScript_survivesBothRemoteCommandWrappers() throws {
        for usesServiceAccount in [true, false] {
            let path = target.appendingPathComponent("wrapped-\(usesServiceAccount).png").path
            let destination = RemotePasteTransfer.Destination(
                sshTarget: "host", port: nil, identityFile: nil, usesServiceAccount: usesServiceAccount
            )
            let command = RemotePasteTransfer.remoteCommand(
                RemotePasteTransfer.receiveScript(remotePath: path, bytes: 4), for: destination
            )
            XCTAssertEqual(try receive(Data("abcd".utf8), at: path, expecting: 4, command: command), 0)
            XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "abcd")
        }
        XCTAssertEqual(try targetNames(), ["wrapped-false.png", "wrapped-true.png"])
    }

    private func receive(
        _ data: Data,
        at path: String,
        expecting bytes: Int64,
        command: String? = nil
    ) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command ?? RemotePasteTransfer.receiveScript(remotePath: path, bytes: bytes)]
        let input = Pipe()
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        input.fileHandleForWriting.write(data)
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        return process.terminationStatus
    }

    func test_sshLoginDestination_putsSideChannelOptionsFirstAndRunsAsTheLoginAccount() throws {
        let destination = RemotePasteTransfer.Destination(
            sshTarget: "root@jw-server",
            port: nil,
            identityFile: nil,
            options: PaneSSHSession.sideChannelOptions + ["-o", "BatchMode=no", "-p", "2222"],
            authSocket: "/tmp/agent.sock",
            usesServiceAccount: false
        )

        let process = try XCTUnwrap(PaneFileTransfer.process("true", on: .ssh(destination)))
        let arguments = try XCTUnwrap(process.arguments)

        // ssh keeps the first value of an option, so the side channel's
        // BatchMode must precede the user's.
        let batch = try XCTUnwrap(arguments.firstIndex(of: "BatchMode=yes"))
        XCTAssertLessThan(batch, try XCTUnwrap(arguments.firstIndex(of: "BatchMode=no")))
        XCTAssertTrue(arguments.contains("ControlMaster=no"))
        XCTAssertEqual(Array(arguments.suffix(3)), [
            "--", "root@jw-server", "exec /bin/sh -c " + RemotePasteTransfer.shellQuote("true"),
        ])
        XCTAssertEqual(process.environment?["SSH_AUTH_SOCK"], "/tmp/agent.sock")
    }

    func test_sshLoginDestination_nothingWhenTheForegroundIsNotSSH() {
        XCTAssertNil(PaneSSHSession.destination(foregroundProcessGroup: 0))
        XCTAssertNil(PaneSSHSession.destination(foregroundProcessGroup: UInt64(getpid())))
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

final class SSHRelaySuggestionTests: XCTestCase {
    private typealias Login = SSHRelaySuggestion.Login

    func testOnlyAnInteractiveLoginIsReported() {
        XCTAssertEqual(
            SSHRelaySuggestion.login(fromSSHArguments: ["ssh", "-p", "2222", "-l", "deploy", "jw-server"]),
            Login(target: "jw-server", loginUser: "deploy", port: 2222)
        )
        XCTAssertEqual(
            SSHRelaySuggestion.login(fromSSHArguments: ["ssh", "-A", "root@jw-server"]),
            Login(target: "root@jw-server", loginUser: nil, port: nil)
        )
        XCTAssertEqual(
            SSHRelaySuggestion.login(fromSSHArguments: ["ssh", "jw-server", "-p", "2222", "-l", "deploy"]),
            Login(target: "jw-server", loginUser: "deploy", port: 2222)
        )
        // A remote command exits when it is done: there is no shell to keep.
        XCTAssertNil(SSHRelaySuggestion.login(fromSSHArguments: ["ssh", "jw-server", "uptime"]))
        // Forwarding-only and control invocations are not logins.
        XCTAssertNil(SSHRelaySuggestion.login(fromSSHArguments: ["ssh", "-N", "-L", "1:h:2", "jw-server"]))
        XCTAssertNil(SSHRelaySuggestion.login(fromSSHArguments: ["ssh", "-O", "exit", "jw-server"]))
        XCTAssertNil(SSHRelaySuggestion.login(fromSSHArguments: ["ssh"]))
    }

    /// ssh keeps the first user and port it gets, from `-l`/`-p` or `-o`,
    /// and either beats `user@` in the target (OpenSSH 10.5, `ssh -G`).
    func testTheUserAndPortAreTheOnesSSHUses() {
        func login(_ arguments: String...) -> Login? {
            SSHRelaySuggestion.login(fromSSHArguments: ["ssh"] + arguments)
        }
        XCTAssertEqual(login("-o", "User=deploy", "-o", "Port=2222", "build"),
                       Login(target: "build", loginUser: "deploy", port: 2222))
        XCTAssertEqual(login("-oUser=deploy", "-oport 2222", "build"),
                       Login(target: "build", loginUser: "deploy", port: 2222))
        XCTAssertEqual(login("-l", "a", "-o", "User=b", "-p", "1", "-o", "Port=2", "build"),
                       Login(target: "build", loginUser: "a", port: 1))
        XCTAssertEqual(login("-o", "User=b", "-l", "a", "-o", "Port=2", "-p", "1", "build"),
                       Login(target: "build", loginUser: "b", port: 2))
        XCTAssertEqual(login("-l", "a", "-l", "b", "build")?.loginUser, "a")
        XCTAssertNil(login("-o", "ForwardAgent=yes", "build")?.loginUser)

        let root = PeerHostProfile(sshTarget: "root@build")
        let edge = PeerHostProfile(sshTarget: "edge", sshPort: 22)
        func match(_ arguments: String...) -> UUID? {
            SSHRelaySuggestion.login(fromSSHArguments: ["ssh"] + arguments)
                .flatMap { SSHRelaySuggestion.matchingProfile(for: $0, in: [root, edge]) }?.id
        }
        XCTAssertEqual(match("build"), root.id)
        // The login is deploy's, not root's, so root's profile is not it.
        XCTAssertNil(match("-o", "User=deploy", "build"))
        XCTAssertNil(match("-l", "deploy", "root@build"))
        XCTAssertNil(match("-o", "Port=2222", "edge"))
        XCTAssertEqual(match("-o", "Port=22", "edge"), edge.id)
    }

    func testOneTargetSavedTwiceIsAmbiguous() {
        let first = PeerHostProfile(sshTarget: "build", sshPort: 22)
        let second = PeerHostProfile(sshTarget: "build", sshPort: 2222)
        let profiles = [first, second]
        XCTAssertNil(SSHRelaySuggestion.matchingProfile(
            for: Login(target: "build", loginUser: nil, port: nil), in: profiles
        ))
        XCTAssertEqual(SSHRelaySuggestion.matchingProfile(
            for: Login(target: "build", loginUser: nil, port: 2222), in: profiles
        )?.id, second.id)
    }

    func testAMatchingProfileIsFoundByTargetThenByHost() {
        let alias = PeerHostProfile(sshTarget: "jwserver69")
        let root = PeerHostProfile(sshTarget: "root@build")
        let deploy = PeerHostProfile(sshTarget: "deploy@build")
        let ported = PeerHostProfile(sshTarget: "edge", sshPort: 2200)
        let profiles = [alias, root, deploy, ported]
        func match(_ login: Login) -> UUID? {
            SSHRelaySuggestion.matchingProfile(for: login, in: profiles)?.id
        }

        XCTAssertEqual(match(Login(target: "root@build", loginUser: nil, port: nil)), root.id)
        // A user the profile leaves to ssh-config still names that host.
        XCTAssertEqual(match(Login(target: "root@JWServer69", loginUser: nil, port: nil)), alias.id)
        XCTAssertEqual(match(Login(target: "build", loginUser: "deploy", port: nil)), deploy.id)
        // Two accounts on one host and no user typed: pick neither.
        XCTAssertNil(match(Login(target: "build", loginUser: nil, port: nil)))
        XCTAssertNil(match(Login(target: "admin@build", loginUser: nil, port: nil)))
        XCTAssertEqual(match(Login(target: "edge", loginUser: nil, port: nil)), ported.id)
        XCTAssertNil(match(Login(target: "edge", loginUser: nil, port: 22)))
        XCTAssertNil(match(Login(target: "elsewhere", loginUser: nil, port: nil)))
    }

    func testSSHConfigDumpGivesTheResolvedAccount() async {
        let dump = "user deploy\nhostname 10.0.0.9\nport 2200\nidentityfile ~/.ssh/id\n"
        XCTAssertEqual(
            SSHRelaySuggestion.resolved(fromSSHConfigDump: dump),
            SSHRelaySuggestion.Resolved(host: "10.0.0.9", user: "deploy", port: 2200)
        )
        XCTAssertNil(SSHRelaySuggestion.resolved(fromSSHConfigDump: "hostname h\nport 22\n"))

        // The real ssh, with no connection made.
        let resolved = await SSHRelaySuggestion.resolve(sshTarget: "someone@relay-unit.invalid", port: 2222)
        XCTAssertEqual(resolved?.host, "relay-unit.invalid")
        XCTAssertEqual(resolved?.user, "someone")
        XCTAssertEqual(resolved?.port, 2222)
        let rejected = await SSHRelaySuggestion.resolve(sshTarget: "-oProxyCommand=x", port: nil)
        XCTAssertNil(rejected)
    }

    func testAnAliasFindsTheProfileForTheSameAccount() {
        let account = SSHRelaySuggestion.Resolved(host: "10.0.0.9", user: "deploy", port: 22)
        let saved = PeerHostProfile(sshTarget: "build")
        let other = PeerHostProfile(sshTarget: "edge")
        XCTAssertEqual(
            SSHRelaySuggestion.matchingProfile(resolved: account, in: [(saved, account), (other, nil)])?.id,
            saved.id
        )
        // Another user on the same machine is another account.
        let root = SSHRelaySuggestion.Resolved(host: "10.0.0.9", user: "root", port: 22)
        XCTAssertNil(SSHRelaySuggestion.matchingProfile(resolved: root, in: [(saved, account)]))
        // Two profiles for one account: pick neither.
        XCTAssertNil(SSHRelaySuggestion.matchingProfile(resolved: account, in: [(saved, account), (other, account)]))
    }

    func testAnEndReportThatOvertookItsStartWins() {
        let panel = UUID()
        XCTAssertTrue(SSHRelaySuggestion.acceptReport(panelId: panel, shell: "42", sequence: 2))
        XCTAssertFalse(SSHRelaySuggestion.acceptReport(panelId: panel, shell: "42", sequence: 1))
        XCTAssertTrue(SSHRelaySuggestion.acceptReport(panelId: panel, shell: "42", sequence: 3))
        // Another shell in the same pane (a nested one) has its own counter.
        XCTAssertTrue(SSHRelaySuggestion.acceptReport(panelId: panel, shell: "43", sequence: 1))
    }

    /// A start report accepted first but applied on main after the end report
    /// that followed it must not bring the banner back.
    func testOnlyTheNewestAcceptedReportIsApplied() {
        let panel = UUID()
        XCTAssertTrue(SSHRelaySuggestion.acceptReport(panelId: panel, shell: "42", sequence: 1))
        XCTAssertTrue(SSHRelaySuggestion.isNewestReport(panelId: panel, shell: "42", sequence: 1))
        XCTAssertTrue(SSHRelaySuggestion.acceptReport(panelId: panel, shell: "42", sequence: 2))
        XCTAssertFalse(SSHRelaySuggestion.isNewestReport(panelId: panel, shell: "42", sequence: 1))
        XCTAssertTrue(SSHRelaySuggestion.isNewestReport(panelId: panel, shell: "42", sequence: 2))
        XCTAssertFalse(SSHRelaySuggestion.isNewestReport(panelId: UUID(), shell: "42", sequence: 2))
    }

    private func sshConfigFile(_ contents: String) throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ssh-resolve-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("config")
        try contents.write(to: file, atomically: true, encoding: .utf8)
        return file.path
    }

    /// `ssh -G` prints the account an alias stands for without connecting.
    func testResolveReadsTheAccountAnAliasStandsFor() async throws {
        let config = try sshConfigFile("""
        Host rt-alias
          HostName example.invalid
          User deploy
          Port 2222
        """)
        let resolved = await SSHRelaySuggestion.resolve(sshTarget: "rt-alias", port: nil, configFile: config)
        XCTAssertEqual(
            resolved,
            SSHRelaySuggestion.Resolved(host: "example.invalid", user: "deploy", port: 2222)
        )
    }

    /// A `Match exec` that never returns must not hold the caller: resolve
    /// gives up at its deadline and answers nil.
    func testResolveGivesUpAtItsDeadline() async throws {
        // The Match exec command writes its own PID, then becomes the sleep
        // (`exec`), so the test checks exactly the process it started and
        // nothing else on the host that happens to run a sleep.
        // A fixed directory and a UUID name: the path has no space or quote
        // that the ssh config string or the shell command could split on.
        let pidFile = "/tmp/termmesh-resolve-deadline-\(UUID().uuidString).pid"
        defer { try? FileManager.default.removeItem(atPath: pidFile) }
        let config = try sshConfigFile("""
        Match exec "echo $$ > '\(pidFile)'; exec sleep 5"
          User never
        Host *
          HostName slow.invalid
          User deploy
        """)
        let start = Date()
        let result = await SSHRelaySuggestion.resolve(
            sshTarget: "rt-slow", port: nil, configFile: config, timeout: 0.5
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertNil(result)
        XCTAssertGreaterThanOrEqual(elapsed, 0.4, "ssh ended early, so the deadline was not exercised")
        XCTAssertLessThan(elapsed, 3, "resolve waited for the Match exec instead of its deadline")

        let written = try String(contentsOfFile: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(pid_t(written), "the Match exec command never wrote its PID")
        // It ran in ssh's process group, so the deadline signalled it too.
        // Signals land asynchronously; give it a second.
        func isRunning() -> Bool { kill(pid, 0) == 0 || errno == EPERM }
        let gone = Date().addingTimeInterval(1)
        while isRunning(), Date() < gone {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertFalse(isRunning(), "the Match exec command (pid \(pid)) outlived resolve")
    }
}
