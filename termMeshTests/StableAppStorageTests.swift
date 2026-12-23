import Combine
import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// `@AppStorage` reports a key that contains a period as changed on every
/// `UserDefaults` change. `StableAppStorage` must publish such a key only
/// when its own value changes.
final class StableAppStorageTests: XCTestCase {
    private var suiteName: String!
    private var store: UserDefaults!

    override func setUpWithError() throws {
        suiteName = "stable-app-storage-\(UUID().uuidString)"
        store = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        store.removePersistentDomain(forName: suiteName)
    }

    func testReadsTheDefaultUntilTheKeyIsWritten() {
        let observer = StableDefaultsRegistry.observer(key: "reviewBoard.enabled", defaultValue: true, store: store)
        XCTAssertTrue(observer.value)

        store.set(false, forKey: "reviewBoard.enabled")
        XCTAssertFalse(observer.value)
    }

    func testAnotherKeysWriteDoesNotPublish() {
        let observer = StableDefaultsRegistry.observer(key: "shortcut.newTab", defaultValue: Data(), store: store)
        var publishes = 0
        let subscription = observer.objectWillChange.sink { publishes += 1 }
        defer { subscription.cancel() }

        store.set("300 165 1200 800", forKey: "NSWindow Frame primary")
        store.set(1, forKey: "sidebar.width")
        XCTAssertEqual(publishes, 0)

        store.set(Data([1]), forKey: "shortcut.newTab")
        XCTAssertEqual(publishes, 1)
        XCTAssertEqual(observer.value, Data([1]))

        store.set(Data([1]), forKey: "shortcut.newTab")
        XCTAssertEqual(publishes, 1, "the same value written again is not a change")
    }

    func testWritesReachTheStoreAndEveryUseOfTheKey() {
        let first = StableDefaultsRegistry.observer(key: "cliPath.claude", defaultValue: "", store: store)
        let second = StableDefaultsRegistry.observer(key: "cliPath.claude", defaultValue: "", store: store)

        first.write("/usr/local/bin/claude")
        XCTAssertEqual(store.string(forKey: "cliPath.claude"), "/usr/local/bin/claude")
        XCTAssertEqual(second.value, "/usr/local/bin/claude")
    }

    func testDeclarationsWithDifferentDefaultsKeepTheirOwn() {
        let collapsed = StableDefaultsRegistry.observer(key: "sidebar.section.collapsed", defaultValue: true, store: store)
        let expanded = StableDefaultsRegistry.observer(key: "sidebar.section.collapsed", defaultValue: false, store: store)
        XCTAssertTrue(collapsed.value)
        XCTAssertFalse(expanded.value)
    }

    /// `AnyHashable(0)` equals `AnyHashable(0.0)`, so the value type has to be
    /// part of the identity or the second declaration evicts the first.
    func testDeclarationsOfDifferentTypesWithEqualDefaultsBothFollowTheKey() {
        let integer = StableDefaultsRegistry.observer(key: "pasteShelf.panel.size", defaultValue: 0, store: store)
        let double = StableDefaultsRegistry.observer(key: "pasteShelf.panel.size", defaultValue: 0.0, store: store)

        store.set(5, forKey: "pasteShelf.panel.size")
        XCTAssertEqual(integer.value, 5)
        XCTAssertEqual(double.value, 5.0)
    }

    func testAWriteFromABackgroundThreadPublishesOnTheMainThread() {
        let observer = StableDefaultsRegistry.observer(key: "sidebar.axis.enabled", defaultValue: true, store: store)
        let published = expectation(description: "published on the main thread")
        let subscription = observer.$value.dropFirst().sink { value in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertFalse(value)
            published.fulfill()
        }
        defer { subscription.cancel() }

        let store = self.store!
        DispatchQueue.global().async { store.set(false, forKey: "sidebar.axis.enabled") }
        wait(for: [published], timeout: 2)
        XCTAssertFalse(observer.value)
    }

    func testAnIntegerStoredForADoubleKeyReadsAsADouble() {
        store.set(320, forKey: "reviewBoard.width")
        let observer = StableDefaultsRegistry.observer(key: "reviewBoard.width", defaultValue: 280.0, store: store)
        XCTAssertEqual(observer.value, 320.0)
    }

    /// Keeps the conversion: a new `@AppStorage` on a key with a period would
    /// bring the whole-window re-evaluation back without any visible symptom.
    func testSourcesDoNotReadADottedKeyWithAppStorage() throws {
        let sources = findProjectRoot().appendingPathComponent("Sources")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var files: [(name: String, text: String)] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            files.append((url.lastPathComponent, try String(contentsOf: url, encoding: .utf8)))
        }

        let audit = try DottedKeyAudit(files: files)
        XCTAssertEqual(audit.offenders, [], "use @StableAppStorage for a key that contains a period")
        XCTAssertEqual(audit.unresolved, [], "could not read these keys; spell the key as `Type.constant` or a literal")
    }

    func testTheAuditFindsADottedKeyHoweverItIsSpelled() throws {
        let audit = try DottedKeyAudit(files: [
            ("Settings.swift", """
            enum PlainSettings { static let widthKey = "sidebarWidth" }
            enum DottedSettings { static let widthKey = "sidebar.width" }
            """),
            ("Views.swift", """
            @AppStorage("plainKey") private var a = 0
            @AppStorage("dotted.key") private var b = 0
            @AppStorage(PlainSettings.widthKey) private var c = 0.0
            @AppStorage(DottedSettings.widthKey) private var d = 0.0
            @AppStorage(KeyboardShortcutSettings.Action.newTab.defaultsKey) private var e = Data()
            @AppStorage(Missing.key) private var f = 0
            @StableAppStorage("dotted.key") private var g = 0
            /// `@AppStorage("commented.key")` in a comment is not a use.
            enum Local {
                static let ownKey = "local.key"
                @AppStorage(ownKey) private var h = 0
            }
            """),
        ])
        XCTAssertEqual(audit.offenders, [
            "Views.swift:2 \"dotted.key\"",
            "Views.swift:4 DottedSettings.widthKey = \"sidebar.width\"",
            "Views.swift:5 KeyboardShortcutSettings.Action.newTab.defaultsKey",
            "Views.swift:11 ownKey = \"local.key\"",
        ])
        XCTAssertEqual(audit.unresolved, ["Views.swift:6 Missing.key"])
    }

    /// A type nested above a constant does not own it: `Daemon.portKey` below
    /// is declared after `Window` closes.
    func testAConstantAfterANestedTypeBelongsToTheOuterType() throws {
        let audit = try DottedKeyAudit(files: [
            ("Daemon.swift", """
            final class Daemon {
                struct Window {
                    static let innerKey = "window.inner"
                }

                static let portKey = "daemonPort"
                static let dottedKey = "daemon.dotted"
            }
            """),
            ("Views.swift", """
            @AppStorage(Daemon.portKey) private var a = 0
            @AppStorage(Daemon.dottedKey) private var b = 0
            @AppStorage(Daemon.Window.innerKey) private var c = 0
            """),
        ])
        XCTAssertEqual(audit.offenders, [
            "Views.swift:2 Daemon.dottedKey = \"daemon.dotted\"",
            "Views.swift:3 Daemon.Window.innerKey = \"window.inner\"",
        ])
        XCTAssertEqual(audit.unresolved, [])
    }

    /// On one line, a nested type that has already closed does not own the
    /// constant after it.
    func testAConstantAfterANestedTypeOnTheSameLineBelongsToTheOuterType() throws {
        let audit = try DottedKeyAudit(files: [
            ("Daemon.swift", """
            final class Daemon { struct Window {} static let portKey = "daemonPort" }
            enum Outer { enum Inner { static let innerKey = "inner.key" } static let outerKey = "outer.key" }
            """),
            ("Views.swift", """
            @AppStorage(Daemon.portKey) private var a = 0
            @AppStorage(Outer.Inner.innerKey) private var b = 0
            @AppStorage(Outer.outerKey) private var c = 0
            """),
        ])
        XCTAssertEqual(audit.offenders, [
            "Views.swift:2 Outer.Inner.innerKey = \"inner.key\"",
            "Views.swift:3 Outer.outerKey = \"outer.key\"",
        ])
        XCTAssertEqual(audit.unresolved, [])
    }

    /// Every `@AppStorage` in a set of sources whose key contains a period.
    private struct DottedKeyAudit {
        private(set) var offenders: [String] = []
        private(set) var unresolved: [String] = []

        init(files: [(name: String, text: String)]) throws {
            let usage = try NSRegularExpression(pattern: #"@AppStorage\(\s*([^,)]+)"#)
            let typeDeclaration = try NSRegularExpression(pattern: #"(?:enum|struct|class|extension|actor)\s+(\w+)"#)
            let constant = try NSRegularExpression(
                pattern: #"static\s+(?:let|var)\s+(\w+)\s*(?::\s*String)?\s*=\s*"([^"]*)""#
            )

            // A constant belongs to the type that encloses it, so two types
            // can each have a `widthKey`. The enclosing type is the nearest
            // one declared before the constant that is still open: on an
            // earlier line it has less indentation (a nested type declared
            // above the constant is as deep as the constant and has already
            // closed), and on the same line more of its braces open than
            // close before the constant.
            var constants: [String: String] = [:]
            // A key spelled without its type is looked up in its own file.
            var constantsByFile: [String: [String: String]] = [:]
            for file in files {
                let text = file.text as NSString
                let whole = NSRange(location: 0, length: text.length)
                func line(at offset: Int) -> (start: Int, indent: Int) {
                    let lineRange = text.lineRange(for: NSRange(location: offset, length: 0))
                    let content = text.substring(with: lineRange)
                    return (lineRange.location, content.prefix { $0 == " " || $0 == "\t" }.count)
                }
                let types = typeDeclaration.matches(in: file.text, range: whole).map {
                    (offset: $0.range.location, line: line(at: $0.range.location),
                     name: text.substring(with: $0.range(at: 1)))
                }
                for match in constant.matches(in: file.text, range: whole) {
                    let constantLine = line(at: match.range.location)
                    guard let owner = types.last(where: { type in
                        guard type.offset < match.range.location else { return false }
                        guard type.line.start == constantLine.start else {
                            return type.line.indent < constantLine.indent
                        }
                        let between = text.substring(
                            with: NSRange(location: type.offset, length: match.range.location - type.offset)
                        )
                        return between.filter { $0 == "{" }.count > between.filter { $0 == "}" }.count
                    }) else { continue }
                    let name = text.substring(with: match.range(at: 1))
                    constants["\(owner.name).\(name)"] = text.substring(with: match.range(at: 2))
                    constantsByFile[file.name, default: [:]][name] = text.substring(with: match.range(at: 2))
                }
            }

            for file in files {
                for (number, line) in file.text.components(separatedBy: "\n").enumerated() {
                    guard !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") else { continue }
                    let lineText = line as NSString
                    guard let match = usage.firstMatch(in: line, range: NSRange(location: 0, length: lineText.length)) else {
                        continue
                    }
                    let argument = lineText.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
                    let place = "\(file.name):\(number + 1) \(argument)"
                    if argument.hasPrefix("\"") {
                        if argument.contains(".") { offenders.append(place) }
                    } else if argument.hasSuffix(".defaultsKey") {
                        // Every `KeyboardShortcutSettings` key is `shortcut.<action>`.
                        offenders.append(place)
                    } else if let key = argument.contains(".")
                        ? constants[argument.split(separator: ".").suffix(2).joined(separator: ".")]
                        : constantsByFile[file.name]?[argument] {
                        if key.contains(".") { offenders.append("\(place) = \"\(key)\"") }
                    } else {
                        unresolved.append(place)
                    }
                }
            }
        }
    }

    private func findProjectRoot() -> URL {
        var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for _ in 0..<10 {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("GhosttyTabs.xcodeproj").path) {
                return directory
            }
            directory = directory.deletingLastPathComponent()
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    }
}
