import PeerProto
import XCTest
import os

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// Runtime ownership and durable peer capability are independent of the GUI
/// peer-server Auto-start preference.
final class DaemonLifetimeTests: XCTestCase {

    /// The daemon serializes `UsageTickAgent` with serde's field names, so the
    /// two cache counters arrive as `cache_read_input_tokens` and
    /// `cache_creation_input_tokens`. Reading the Swift property spelling
    /// instead returned 0 for both without any decode error.
    /// The exit record is what tells an orderly shutdown from an abort or a
    /// kill after the daemon's own log is gone, so each case must read
    /// differently.
    func test_daemonExitSummaryTellsShutdownAbortAndKillApart() {
        XCTAssertEqual(
            TermMeshDaemon.daemonExitSummary(status: 0, reason: .exit),
            "exit 0 (orderly shutdown)"
        )
        XCTAssertEqual(
            TermMeshDaemon.daemonExitSummary(status: 2, reason: .exit),
            "exit 2 (shutdown budget spent, forced exit)"
        )
        XCTAssertEqual(
            TermMeshDaemon.daemonExitSummary(status: 101, reason: .exit),
            "exit 101 (panic reached main)"
        )
        XCTAssertEqual(
            TermMeshDaemon.daemonExitSummary(status: SIGABRT, reason: .uncaughtSignal),
            "signal 6 (SIGABRT, an abort such as a panic that could not unwind)"
        )
        XCTAssertEqual(
            TermMeshDaemon.daemonExitSummary(status: SIGKILL, reason: .uncaughtSignal),
            "signal 9 (SIGKILL)"
        )
    }

    // MARK: - DaemonSocketDirectory

    private let userDirectory = "/var/folders/ab/cd/T/"

    private func live(_ directory: String, startedAt: UInt64?) -> DaemonSocketDirectory.LiveDaemon {
        .init(directory: directory, startedAt: startedAt)
    }

    func test_aRelaunchByHomebrewFindsTheDaemonInTheUserDirectory() {
        XCTAssertEqual(
            DaemonSocketDirectory.candidates(
                userDirectory: userDirectory, inherited: "/private/tmp", lastUsed: nil
            ),
            [userDirectory, "/private/tmp"]
        )
        XCTAssertEqual(
            DaemonSocketDirectory.choose(
                userDirectory: userDirectory, lastUsed: nil, live: [live(userDirectory, startedAt: 1)]
            ),
            userDirectory
        )
    }

    func test_withoutADaemonTheUserDirectoryIsUsed() {
        for lastUsed in [nil, "/private/tmp"] {
            XCTAssertEqual(
                DaemonSocketDirectory.choose(userDirectory: userDirectory, lastUsed: lastUsed, live: []),
                userDirectory
            )
        }
    }

    func test_aDaemonLeftInTheHomebrewDirectoryKeepsItsPanes() {
        XCTAssertEqual(
            DaemonSocketDirectory.choose(
                userDirectory: userDirectory, lastUsed: nil, live: [live("/private/tmp", startedAt: 1)]
            ),
            "/private/tmp"
        )
    }

    func test_ofTwoDaemonsTheOneUsedLastWinsAndThenTheOneStartedLast() {
        let both = [live(userDirectory, startedAt: 1), live("/private/tmp", startedAt: 2)]
        XCTAssertEqual(
            DaemonSocketDirectory.choose(userDirectory: userDirectory, lastUsed: nil, live: both),
            "/private/tmp"
        )
        XCTAssertEqual(
            DaemonSocketDirectory.choose(userDirectory: userDirectory, lastUsed: userDirectory, live: both),
            userDirectory
        )
        XCTAssertEqual(
            DaemonSocketDirectory.choose(
                userDirectory: userDirectory, lastUsed: nil,
                live: [live(userDirectory, startedAt: 1), live("/private/tmp", startedAt: nil)]
            ),
            userDirectory
        )
    }

    func test_oneDirectorySpelledTwoWaysIsOneCandidate() {
        XCTAssertEqual(
            DaemonSocketDirectory.candidates(
                userDirectory: userDirectory, inherited: "/private/var/folders/ab/cd/T", lastUsed: "/tmp/"
            ),
            ["/tmp/", userDirectory]
        )
    }

    func test_onlyASocketSomethingListensOnIsALiveDaemon() throws {
        let directory = "/tmp/dsd-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        XCTAssertNil(DaemonSocketDirectory.liveDaemon(in: directory))

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: Array("\(directory)/term-meshd.sock".utf8))
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(fd, 8), 0)
        XCTAssertEqual(
            DaemonSocketDirectory.liveDaemon(in: directory),
            live(directory, startedAt: TerminalController.processStartTime(of: getpid()))
        )
        XCTAssertNil(
            DaemonSocketDirectory.liveDaemon(in: directory, ownedBy: geteuid() + 1),
            "another user's listener is not this user's daemon"
        )

        close(fd)
        XCTAssertNil(DaemonSocketDirectory.liveDaemon(in: directory), "a socket file nobody listens on is not a daemon")
    }

    /// Runs the launch step without touching this process's `TMPDIR` or looking
    /// for the daemons of the Mac the tests run on.
    private func resolveAtLaunch(
        inherited: String?, lastUsed: String? = nil,
        environment extra: [String: String] = [:],
        live running: [DaemonSocketDirectory.LiveDaemon]
    ) throws -> (temporaryDirectory: String?, lastUsed: String?) {
        let suite = "DaemonLifetimeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        if let lastUsed { defaults.set(lastUsed, forKey: DaemonSocketDirectory.lastUsedKey) }
        var environment = extra
        environment["TMPDIR"] = inherited
        var written: String?
        DaemonSocketDirectory.resolveAtLaunch(
            environment: environment,
            bundleIdentifier: "com.termmesh.app",
            userDirectory: userDirectory,
            defaults: defaults,
            findDaemon: { directory in running.first { $0.directory == directory } },
            setTemporaryDirectory: { written = $0 }
        )
        return (written, defaults.string(forKey: DaemonSocketDirectory.lastUsedKey))
    }

    func test_launchReplacesTheInheritedDirectoryAndRemembersTheChoice() throws {
        let afterBrew = try resolveAtLaunch(
            inherited: "/private/tmp", live: [live(userDirectory, startedAt: 1)]
        )
        XCTAssertEqual(afterBrew.temporaryDirectory, userDirectory)
        XCTAssertEqual(afterBrew.lastUsed, userDirectory)

        let fromTheDock = try resolveAtLaunch(
            inherited: userDirectory, lastUsed: "/private/tmp",
            live: [live(userDirectory, startedAt: 2), live("/private/tmp", startedAt: 1)]
        )
        XCTAssertEqual(fromTheDock.temporaryDirectory, "/private/tmp")
        XCTAssertEqual(fromTheDock.lastUsed, "/private/tmp")

        let lastDaemonGone = try resolveAtLaunch(inherited: nil, lastUsed: "/private/tmp", live: [])
        XCTAssertEqual(lastDaemonGone.temporaryDirectory, userDirectory)
        XCTAssertEqual(lastDaemonGone.lastUsed, userDirectory)
    }

    func test_launchLeavesADirectoryThatIsAlreadyRight() throws {
        let normal = try resolveAtLaunch(
            inherited: "/private/var/folders/ab/cd/T", live: [live(userDirectory, startedAt: 1)]
        )
        XCTAssertNil(normal.temporaryDirectory)
        XCTAssertEqual(normal.lastUsed, userDirectory)

        let ownDaemon = try resolveAtLaunch(
            inherited: "/private/tmp", environment: ["TERMMESH_DAEMON_UNIX_PATH": "/tmp/own.sock"],
            live: [live(userDirectory, startedAt: 1)]
        )
        XCTAssertNil(ownDaemon.temporaryDirectory)
        XCTAssertNil(ownDaemon.lastUsed)
    }

    func test_buildsWithTheirOwnDaemonKeepTheirDirectory() {
        XCTAssertTrue(DaemonSocketDirectory.isResolved(environment: [:], bundleIdentifier: "com.termmesh.app"))
        XCTAssertFalse(DaemonSocketDirectory.isResolved(
            environment: ["TERMMESH_DAEMON_UNIX_PATH": "/tmp/own.sock"], bundleIdentifier: "com.termmesh.app"
        ))
        XCTAssertFalse(DaemonSocketDirectory.isResolved(environment: [:], bundleIdentifier: "com.termmesh.app.debug.tag"))
        XCTAssertFalse(DaemonSocketDirectory.isResolved(
            environment: ["XCTestConfigurationFilePath": "/x"], bundleIdentifier: "com.termmesh.app"
        ))
    }

    func test_usageTickCacheCountersDecodeFromTheDaemonWireNames() {
        let parsed = TermMeshDaemon.parseUsageTickAgents(
            [[
                "name": "explorer",
                "input_tokens": NSNumber(value: 8200),
                "output_tokens": NSNumber(value: 1300),
                "cache_read_input_tokens": NSNumber(value: 22000),
                "cache_creation_input_tokens": NSNumber(value: 13000),
            ]],
            now: Date()
        )

        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.name, "explorer")
        XCTAssertEqual(parsed.first?.snapshot.inputTokens, 8200)
        XCTAssertEqual(parsed.first?.snapshot.outputTokens, 1300)
        XCTAssertEqual(parsed.first?.snapshot.cacheReadTokens, 22000)
        XCTAssertEqual(parsed.first?.snapshot.cacheCreationTokens, 13000)
    }

    /// The Swift property spelling is not a second accepted name. Keeping this
    /// explicit stops a future edit from "fixing" a mismatch by accepting both
    /// and hiding which side is actually wrong.
    func test_usageTickIgnoresTheSwiftPropertySpellingForCacheCounters() {
        let parsed = TermMeshDaemon.parseUsageTickAgents(
            [[
                "name": "explorer",
                "cache_read_tokens": NSNumber(value: 22000),
                "cache_creation_tokens": NSNumber(value: 13000),
            ]],
            now: Date()
        )

        XCTAssertEqual(parsed.first?.snapshot.cacheReadTokens, 0)
        XCTAssertEqual(parsed.first?.snapshot.cacheCreationTokens, 0)
    }

    func test_spawnEnvironmentAlwaysConfiguresOwnerAndBuildScopedPeerSocket() {
        let environment = TermMeshDaemon.daemonEnvironment(
            processEnvironment: ["UNCHANGED": "yes"],
            ownerPID: 1234,
            peerSocketPath: "/tmp/term-meshd-dev-tag-peer.sock"
        )
        XCTAssertEqual(environment["UNCHANGED"], "yes")
        XCTAssertEqual(environment["TERMMESH_OWNER_PID"], "1234")
        XCTAssertEqual(
            environment["TERMMESH_PEER_SOCKET"],
            "/tmp/term-meshd-dev-tag-peer.sock"
        )
    }

    // MARK: - Replacing a daemon that is not this build

    func test_aKnownVersionMismatchRequiresDaemonReplacement() {
        XCTAssertTrue(TermMeshDaemon.daemonRequiresUpgrade(
            runningVersion: "0.194.0", appVersion: "0.195.0"
        ))
        XCTAssertFalse(TermMeshDaemon.daemonRequiresUpgrade(
            runningVersion: "0.195.0", appVersion: "0.195.0"
        ))
    }

    func test_anUnknownVersionNeverDestroysLiveSessions() {
        XCTAssertFalse(TermMeshDaemon.daemonRequiresUpgrade(
            runningVersion: nil, appVersion: "0.195.0"
        ))
        XCTAssertFalse(TermMeshDaemon.daemonRequiresUpgrade(
            runningVersion: "0.194.0", appVersion: nil
        ))
        XCTAssertFalse(TermMeshDaemon.daemonRequiresUpgrade(
            runningVersion: "", appVersion: "0.195.0"
        ))
    }

    func test_automaticUpgradeRequiresAuthoritativeEmptySurfaceInventory() {
        XCTAssertEqual(upgradeDecision(owner: .nobody, liveProjectSurfaces: 0), .replace)
        XCTAssertEqual(upgradeDecision(owner: .nobody, liveProjectSurfaces: 5), .preserveLiveSurfaces(5))
        XCTAssertEqual(upgradeDecision(owner: .nobody, liveProjectSurfaces: nil), .preserveUnknownInventory)
    }

    // MARK: - Replacing a daemon another live process owns

    private let selfPID: Int32 = 19240
    private let foreignPID: Int32 = 85764

    private func upgradeDecision(
        runningVersion: String = "0.258.1",
        appVersion: String = "0.259.0",
        replacementReady: Bool = true,
        canReplaceInPlace: Bool = false,
        owner: TermMeshDaemon.DaemonOwner,
        aliveOwners: Set<Int32> = [],
        liveProjectSurfaces: Int?,
        countShells: () -> Int? = { 0 }
    ) -> TermMeshDaemon.AutomaticUpgradeDecision {
        TermMeshDaemon.automaticUpgradeDecision(
            requiresUpgrade: TermMeshDaemon.daemonRequiresUpgrade(
                runningVersion: runningVersion, appVersion: appVersion
            ),
            replacementReady: replacementReady,
            canReplaceInPlace: canReplaceInPlace,
            owner: owner,
            selfPID: selfPID,
            isProcessAlive: { aliveOwners.contains($0) },
            liveProjectSurfaces: liveProjectSurfaces,
            countShells: countShells
        )
    }

    /// The answers of a 0.315.0 daemon after another client made a workspace
    /// in it: `live_project_surfaces` was 0 and its shell was running.
    func test_aDaemonTooOldToReplaceIsKeptWhileItRunsAnyShell() throws {
        func shells(_ json: String) throws -> Int? {
            TermMeshDaemon.shellsAStopEnds(from: try JSONSerialization.jsonObject(with: Data(json.utf8)))
        }
        let ownShell = #"{"surface_id": "a3c249ca37b65c958e0fec5cc950da43", "title": "shell"}"#
        let seed = #"{"surface_id": "6db2caeb70fc5b7091ad386ac511df2a", "title": "shell 1"}"#
        let used = try shells(#"{"surfaces": [\#(ownShell), \#(seed)]}"#)
        let idle = try shells(#"{"surfaces": [\#(ownShell)]}"#)
        XCTAssertEqual(used, 1)
        XCTAssertEqual(idle, 0, "the shell every daemon starts does not hold the update back")
        XCTAssertEqual(
            upgradeDecision(owner: .nobody, liveProjectSurfaces: 0, countShells: { used }), .preserveLiveSurfaces(1)
        )
        XCTAssertEqual(upgradeDecision(owner: .nobody, liveProjectSurfaces: 0, countShells: { idle }), .replace)
    }

    func test_aDaemonThatCannotSayWhatItRunsIsNotStopped() {
        for answer: Any? in [nil, [String: Any](), ["surfaces": "none"], ["surfaces": [["title": "shell"]]]] {
            let count = TermMeshDaemon.shellsAStopEnds(from: answer)
            XCTAssertNil(count, "\(String(describing: answer))")
            XCTAssertEqual(
                upgradeDecision(owner: .nobody, liveProjectSurfaces: 0, countShells: { count }), .preserveUnknownInventory
            )
        }
    }

    func test_shellsAreCountedOnlyBeforeAStop() {
        let unexpected: () -> Int? = { XCTFail("asked although nothing would be stopped"); return nil }
        _ = upgradeDecision(canReplaceInPlace: true, owner: .nobody, liveProjectSurfaces: 0, countShells: unexpected)
        _ = upgradeDecision(owner: .nobody, liveProjectSurfaces: 3, countShells: unexpected)
        _ = upgradeDecision(runningVersion: "0.259.0", owner: .nobody, liveProjectSurfaces: 0, countShells: unexpected)
    }

    /// 2026-09-30: an untagged DEV unit-test host (0.259.0) replaced the
    /// production daemon (0.258.1) that the production app still owned.
    func test_aLiveForeignOwnerBlocksReplacementInEitherVersionDirection() {
        XCTAssertEqual(
            upgradeDecision(owner: .pid(foreignPID), aliveOwners: [foreignPID], liveProjectSurfaces: 0),
            .preserveLiveOwner(foreignPID)
        )
        XCTAssertEqual(
            upgradeDecision(
                runningVersion: "0.259.0", appVersion: "0.258.1",
                owner: .pid(foreignPID), aliveOwners: [foreignPID], liveProjectSurfaces: 0
            ),
            .preserveLiveOwner(foreignPID)
        )
    }

    func test_aLiveForeignOwnerOutranksLiveSurfaces() {
        XCTAssertEqual(
            upgradeDecision(owner: .pid(foreignPID), aliveOwners: [foreignPID], liveProjectSurfaces: 3),
            .preserveLiveOwner(foreignPID)
        )
    }

    /// The daemon grants the claim under its owner lock, so an app that claimed
    /// the daemon after the status read surfaces here as a refusal.
    func test_aClaimRefusedForALiveOwnerStopsTheReplacement() {
        XCTAssertEqual(
            TermMeshDaemon.replacementClaim(errorMessage: "daemon is owned by live pid 4242"),
            .ownedBy(4242)
        )
    }

    func test_otherClaimAnswersLetTheReplacementProceed() {
        XCTAssertEqual(TermMeshDaemon.replacementClaim(errorMessage: nil), .proceed)
        for refusal in [
            "durable peer listener is unavailable (daemon started without a working TERMMESH_PEER_SOCKET)",
            "daemon shutdown is already committed",
            "could not send daemon request",
        ] {
            XCTAssertEqual(TermMeshDaemon.replacementClaim(errorMessage: refusal), .proceed, refusal)
        }
    }

    func test_anOwnerThatConsentsLetsTheUpgradeProceed() {
        XCTAssertEqual(
            upgradeDecision(owner: .pid(selfPID), aliveOwners: [selfPID], liveProjectSurfaces: 0),
            .replace,
            "this process already owns the daemon"
        )
        XCTAssertEqual(upgradeDecision(owner: .nobody, liveProjectSurfaces: 0), .replace, "the previous app released it")
        XCTAssertEqual(
            upgradeDecision(owner: .pid(foreignPID), aliveOwners: [], liveProjectSurfaces: 0),
            .replace,
            "the previous app died without releasing it"
        )
    }

    /// 2026-12-20: a preview.14 daemon running 27 split and workspace-seed
    /// shells answered `live_project_surfaces: 0`, and the updated app
    /// stopped it. A daemon that can replace itself in place keeps whatever
    /// it runs, so its count must not choose a stop.
    func test_aDaemonThatCanReplaceItselfIsNeverStoppedWhateverItCounts() {
        for count in [0, 1, 27] {
            XCTAssertEqual(
                upgradeDecision(canReplaceInPlace: true, owner: .nobody, liveProjectSurfaces: count),
                .replaceInPlace,
                "count \(count)"
            )
        }
        XCTAssertEqual(
            upgradeDecision(canReplaceInPlace: true, owner: .pid(foreignPID), aliveOwners: [], liveProjectSurfaces: 0),
            .replaceInPlace,
            "the previous app died without releasing it"
        )
    }

    func test_inPlaceStillNeedsTheOwnerAndAPeerHost() {
        XCTAssertEqual(
            upgradeDecision(canReplaceInPlace: true, owner: .pid(foreignPID), aliveOwners: [foreignPID], liveProjectSurfaces: 0),
            .preserveLiveOwner(foreignPID)
        )
        XCTAssertEqual(
            upgradeDecision(canReplaceInPlace: true, owner: .unreported, liveProjectSurfaces: 0),
            .preserveUnreportedOwner
        )
        XCTAssertEqual(
            upgradeDecision(canReplaceInPlace: true, owner: .nobody, liveProjectSurfaces: nil),
            .preserveUnknownInventory,
            "no inventory means no peer host, which daemon.replace refuses"
        )
        XCTAssertEqual(
            upgradeDecision(replacementReady: false, canReplaceInPlace: true, owner: .nobody, liveProjectSurfaces: 0),
            .preserveUnknownInventory,
            "no bundled binary to become"
        )
        XCTAssertEqual(
            upgradeDecision(runningVersion: "0.259.0", canReplaceInPlace: true, owner: .nobody, liveProjectSurfaces: 0),
            .preserveUnknownInventory,
            "nothing to update"
        )
    }

    /// The whole read the start makes, from the status the incident's daemon
    /// sent: a stop needs a daemon too old to replace itself.
    func test_theIncidentStatusUpdatesInPlace() throws {
        let json = #"{"pid": 25400, "version": "0.316.0-preview.14", "owner_pid": null, "live_project_surfaces": 0, "image_started_at_ms": 1766068979000, "replace_blocker": null}"#
        let status = TermMeshDaemon.daemonStatusSnapshot(
            from: try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        )
        let decide = { (status: TermMeshDaemon.DaemonStatusSnapshot) in
            TermMeshDaemon.automaticUpgradeDecision(
                requiresUpgrade: TermMeshDaemon.daemonRequiresUpgrade(
                    runningVersion: status.version, appVersion: "0.316.0-preview.22"
                ),
                replacementReady: true,
                canReplaceInPlace: TermMeshDaemon.supportsInPlaceReplacement(status),
                owner: status.owner,
                selfPID: self.selfPID,
                isProcessAlive: { _ in false },
                liveProjectSurfaces: status.liveProjectSurfaces,
                countShells: { 0 }
            )
        }
        XCTAssertEqual(decide(status), .replaceInPlace)
        var tooOld = status
        tooOld.imageStartedAtMs = nil
        XCTAssertEqual(decide(tooOld), .replace, "a daemon without daemon.replace is still stopped when empty")
    }

    func test_statusSnapshotReadsTheCountOfEverythingAStopEnds() throws {
        let json = #"{"version": "0.316.0", "owner_pid": null, "live_project_surfaces": 15, "live_surfaces": 40}"#
        let status = TermMeshDaemon.daemonStatusSnapshot(
            from: try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        )
        XCTAssertEqual(status.liveSurfaces, 40)
        XCTAssertEqual(status.liveProjectSurfaces, 15)
        XCTAssertNil(
            TermMeshDaemon.daemonStatusSnapshot(from: ["version": "0.316.0", "live_project_surfaces": 0]).liveSurfaces,
            "an older daemon's origin count is not taken for everything a stop ends"
        )
    }

    func test_anUnreportedOwnerNeverAuthorizesReplacement() {
        XCTAssertEqual(upgradeDecision(owner: .unreported, liveProjectSurfaces: 0), .preserveUnreportedOwner)
    }

    func test_aMatchingVersionStillAdoptsWhateverOwnsTheDaemon() {
        XCTAssertEqual(
            upgradeDecision(
                runningVersion: "0.259.0",
                owner: .pid(foreignPID), aliveOwners: [foreignPID], liveProjectSurfaces: 0
            ),
            .preserveUnknownInventory
        )
    }

    func test_statusOwnerDistinguishesNullFromAMissingOrUnusableValue() {
        XCTAssertEqual(TermMeshDaemon.daemonOwner(from: ["version": "0.259.0"]), .unreported)
        XCTAssertEqual(TermMeshDaemon.daemonOwner(from: nil), .unreported)
        XCTAssertEqual(TermMeshDaemon.daemonOwner(from: ["owner_pid": NSNull()]), .nobody)
        XCTAssertEqual(TermMeshDaemon.daemonOwner(from: ["owner_pid": NSNumber(value: 85764)]), .pid(85764))
        for unusable: Any in [
            "85764", NSNumber(value: 0), NSNumber(value: 1), NSNumber(value: -5),
            NSNumber(value: Int64(Int32.max) + 1), NSNumber(value: 12.5), NSNumber(value: true),
        ] {
            XCTAssertEqual(
                TermMeshDaemon.daemonOwner(from: ["owner_pid": unusable]),
                .unreported,
                "\(unusable)"
            )
        }
    }

    func test_statusSnapshotReadsTheWireFields() throws {
        let json = #"{"pid": 29119, "version": "0.259.0", "owner_pid": 85764, "live_project_surfaces": 0}"#
        let response = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        )
        XCTAssertEqual(
            TermMeshDaemon.daemonStatusSnapshot(from: response),
            TermMeshDaemon.DaemonStatusSnapshot(
                version: "0.259.0", owner: .pid(85764), liveProjectSurfaces: 0, pid: 29119
            )
        )
        XCTAssertEqual(
            TermMeshDaemon.daemonStatusSnapshot(from: ["version": ""]),
            TermMeshDaemon.DaemonStatusSnapshot(version: nil, owner: .unreported, liveProjectSurfaces: nil)
        )
    }

    // MARK: - Replacing a daemon in place (`daemon.replace`)

    private func status(
        version: String = "0.316.0",
        pid: Int? = 29119,
        imageStartedAtMs: Int64? = 1_765_000_000_000
    ) -> TermMeshDaemon.DaemonStatusSnapshot {
        TermMeshDaemon.DaemonStatusSnapshot(
            version: version, owner: .nobody, liveProjectSurfaces: 3,
            pid: pid, imageStartedAtMs: imageStartedAtMs
        )
    }

    func test_statusSnapshotReadsTheImageStartTime() throws {
        let json = #"{"pid": 29119, "version": "0.316.0", "owner_pid": null, "live_project_surfaces": 3, "image_started_at_ms": 1765000000000}"#
        let response = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        )
        XCTAssertEqual(TermMeshDaemon.daemonStatusSnapshot(from: response), status())
    }

    /// Only a daemon that reports its image start time has `daemon.replace`;
    /// an older one keeps the upgrade waiting for its shells, as before.
    func test_onlyADaemonReportingItsImageStartIsReplacedInPlace() {
        XCTAssertTrue(TermMeshDaemon.supportsInPlaceReplacement(status()))
        XCTAssertFalse(TermMeshDaemon.supportsInPlaceReplacement(status(imageStartedAtMs: nil)))
    }

    func test_theSamePidWithANewImageAtTheAppVersionIsAReplacement() {
        XCTAssertEqual(
            TermMeshDaemon.inPlaceReplacementOutcome(
                before: status(),
                after: status(version: "0.317.0", imageStartedAtMs: 1_765_000_060_000),
                refusal: "daemon returned no valid JSON response",
                appVersion: "0.317.0"
            ),
            .replaced,
            "a replacement closes the connection unanswered"
        )
    }

    func test_aNewImageThatIsNotThisReplacementIsNotOne() {
        let before = status()
        XCTAssertEqual(
            TermMeshDaemon.inPlaceReplacementOutcome(
                before: before,
                after: status(version: "0.317.0", pid: 30001, imageStartedAtMs: 1_765_000_060_000),
                refusal: nil, appVersion: "0.317.0"
            ),
            .notReplaced,
            "a new pid is a restart, and the shells went with the old one"
        )
        XCTAssertEqual(
            TermMeshDaemon.inPlaceReplacementOutcome(
                before: before,
                after: status(version: "0.318.0", imageStartedAtMs: 1_765_000_060_000),
                refusal: nil, appVersion: "0.317.0"
            ),
            .notReplaced,
            "another binary took over"
        )
    }

    func test_statusSnapshotReadsTheReplaceBlocker() throws {
        let blocked = #"{"pid": 29119, "version": "0.316.0", "owner_pid": null, "replace_blocker": "1 headless agent(s) are running"}"#
        let clear = #"{"pid": 29119, "version": "0.316.0", "owner_pid": null, "replace_blocker": null}"#
        let older = #"{"pid": 29119, "version": "0.316.0", "owner_pid": null}"#
        func snapshot(_ json: String) throws -> TermMeshDaemon.DaemonStatusSnapshot {
            TermMeshDaemon.daemonStatusSnapshot(
                from: try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            )
        }
        let reading = try snapshot(blocked)
        XCTAssertEqual(reading.replaceBlocker, "1 headless agent(s) are running")
        XCTAssertTrue(reading.reportsReplaceBlocker)
        let cleared = try snapshot(clear)
        XCTAssertNil(cleared.replaceBlocker)
        XCTAssertTrue(cleared.reportsReplaceBlocker, "null is an answer: nothing blocks")
        XCTAssertFalse(try snapshot(older).reportsReplaceBlocker)
    }

    func test_replacementPollsAfterTheConnectionClosesOrTheDaemonRefuses() {
        let version = "test-new"
        let old: [String: Any] = ["pid": 42, "version": "test-old", "image_started_at_ms": 100]
        let new: [String: Any] = ["pid": 42, "version": version, "image_started_at_ms": 200]
        let before = TermMeshDaemon.daemonStatusSnapshot(from: old)
        let cases: [(WorktreeCreateError, [String: Any]?, TermMeshDaemon.InPlaceReplacementOutcome)] = [
            (.daemonNotConnected, new, .replaced),
            (.rpcError("busy"), old, .refused("busy")),
            (.daemonNotConnected, nil, .notReplaced),
        ]
        for (error, eventualStatus, expected) in cases {
            var requests: [String] = []
            var now = Date(timeIntervalSince1970: 100)
            var pauses = 0
            let outcome = TermMeshDaemon.pollInPlaceReplacement(
                before: before, appVersion: version,
                replace: {
                    requests.append("replace")
                    return .failure(error)
                },
                status: {
                    requests.append("status")
                    if pauses == 2, let eventualStatus { return .success(eventualStatus) }
                    return .failure(.daemonNotConnected)
                },
                now: { now },
                pause: {
                    pauses += 1
                    now.addTimeInterval(10)
                }
            )
            XCTAssertEqual(outcome, expected)
            XCTAssertEqual(requests, ["replace", "status", "status", "status"])
            XCTAssertEqual(pauses, eventualStatus == nil ? 3 : 2)
        }
    }

    /// Scripted `daemon.status` answers and `daemon.replace` outcomes, and
    /// every state the updater published.
    private final class UpdaterScript: @unchecked Sendable {
        private let lock = NSLock()
        private var statuses: [TermMeshDaemon.DaemonStatusSnapshot?]
        private var outcomes: [TermMeshDaemon.InPlaceReplacementOutcome]
        private(set) var published: [TermMeshDaemon.InPlaceUpdateState] = []
        private(set) var replaceCalls = 0
        var needed = true
        var onPublish: (TermMeshDaemon.InPlaceUpdateState) -> Void = { _ in }

        init(
            statuses: [TermMeshDaemon.DaemonStatusSnapshot?],
            outcomes: [TermMeshDaemon.InPlaceReplacementOutcome]
        ) {
            self.statuses = statuses
            self.outcomes = outcomes
        }

        func updater(
            retryInterval: DispatchTimeInterval = .milliseconds(20),
            replace: ((TermMeshDaemon.DaemonStatusSnapshot) -> Void)? = nil
        ) -> TermMeshDaemon.InPlaceUpdater {
            TermMeshDaemon.InPlaceUpdater(
                queue: DispatchQueue(label: "test.daemon.replace"),
                retryInterval: retryInterval,
                hooks: .init(
                    status: { [self] in
                        lock.withLock { statuses.isEmpty ? nil : statuses.removeFirst() }
                    },
                    stillNeeded: { [self] _ in lock.withLock { needed } },
                    replace: { [self] before in
                        replace?(before)
                        return lock.withLock {
                            replaceCalls += 1
                            return outcomes.isEmpty ? .notReplaced : outcomes.removeFirst()
                        }
                    },
                    publish: { [self] state in
                        lock.withLock { published.append(state) }
                        onPublish(state)
                    }
                )
            )
        }
    }

    private func blocked(_ reason: String?) -> TermMeshDaemon.DaemonStatusSnapshot {
        var snapshot = status()
        snapshot.replaceBlocker = reason
        snapshot.reportsReplaceBlocker = true
        return snapshot
    }

    /// `daemon.replace` can take two minutes. It used to run on the serial
    /// control queue, where every start, stop and restart waited behind it.
    func test_anInPlaceUpdateDoesNotHoldTheControlQueue() {
        let control = DispatchQueue(label: "test.daemon.control")
        let gate = DispatchSemaphore(value: 0)
        let replacing = expectation(description: "the replacement started")
        let controlRan = expectation(description: "a control block ran meanwhile")
        let finished = expectation(description: "the update finished")
        let script = UpdaterScript(statuses: [], outcomes: [.replaced])
        script.onPublish = { if $0 == .idle { finished.fulfill() } }
        let updater = script.updater(replace: { _ in
            replacing.fulfill()
            gate.wait()
        })

        control.async { updater.start(before: self.status()) }
        wait(for: [replacing], timeout: 5)
        control.async { controlRan.fulfill() }
        wait(for: [controlRan], timeout: 2)
        gate.signal()
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(script.published, [.replacing, .idle])
    }

    func test_aRefusedUpdateWaitsForItsCauseAndThenRuns() {
        let finished = expectation(description: "the update ran")
        let reason = "1 headless agent(s) are running"
        let script = UpdaterScript(
            statuses: [blocked(reason), blocked(reason), blocked(nil)],
            outcomes: [.refused(reason), .replaced]
        )
        script.onPublish = { if $0 == .idle { finished.fulfill() } }
        script.updater().start(before: status())
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(script.replaceCalls, 2, "asked again only once the blocker cleared")
        XCTAssertEqual(
            script.published,
            [.replacing, .waiting(reason: reason), .waiting(reason: reason), .replacing, .idle]
        )
    }

    /// A refusal with nothing blocking, such as a binary that cannot read
    /// this daemon's handoff, does not clear by waiting.
    func test_aRefusalWithNothingBlockingEndsTheAttempt() {
        let finished = expectation(description: "the attempt ended")
        let script = UpdaterScript(
            statuses: [blocked(nil)],
            outcomes: [.refused("the new binary cannot read this handoff")]
        )
        script.onPublish = { if case .failed = $0 { finished.fulfill() } }
        script.updater().start(before: status())
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(script.replaceCalls, 1)
        XCTAssertEqual(
            script.published.last, .failed(reason: "the new binary cannot read this handoff")
        )
    }

    /// A daemon older than `replace_blocker` cannot say whether its refusal
    /// clears. Retrying it every interval went on for good when the cause
    /// was permanent; one refusal now ends the attempt.
    func test_aRefusalFromADaemonWithoutTheBlockerFieldIsNotRetried() {
        let finished = expectation(description: "the attempt ended")
        let script = UpdaterScript(
            statuses: [status(), status(), status()],
            outcomes: [.refused("1 headless agent(s) are running"), .replaced]
        )
        script.onPublish = { if case .failed = $0 { finished.fulfill() } }
        script.updater(retryInterval: .milliseconds(10)).start(before: status())
        wait(for: [finished], timeout: 5)
        // Several retry intervals pass; nothing asks again.
        let settled = expectation(description: "time for retries that must not come")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { settled.fulfill() }
        wait(for: [settled], timeout: 2)
        XCTAssertEqual(script.replaceCalls, 1)
        XCTAssertEqual(
            script.published,
            [.replacing, .failed(reason: "1 headless agent(s) are running")]
        )
    }

    /// A daemon at the app's version, spawned or adopted, has nothing left to
    /// update: the notice of a deferred update that ran meanwhile goes away.
    func test_aStartOnACurrentDaemonClearsTheUpdateNotice() {
        let waiting = TermMeshDaemon.InPlaceUpdateState.deferredUntilShellsEnd(
            runningVersion: "0.316.0", liveSurfaces: 2
        )
        XCTAssertEqual(TermMeshDaemon.inPlaceUpdate(waiting, afterStartWithCurrentDaemon: true), .idle)
        XCTAssertEqual(
            TermMeshDaemon.inPlaceUpdate(.failed(reason: "x"), afterStartWithCurrentDaemon: true), .idle
        )
        XCTAssertEqual(
            TermMeshDaemon.inPlaceUpdate(waiting, afterStartWithCurrentDaemon: false), waiting
        )
    }

    /// Stopped, restarted or already current: there is nothing to update.
    func test_anUpdateNoLongerNeededStopsWaiting() {
        let finished = expectation(description: "the wait ended")
        let reason = "1 headless agent(s) are running"
        let script = UpdaterScript(
            statuses: [blocked(reason), blocked(reason)],
            outcomes: [.refused(reason)]
        )
        script.onPublish = { [script] state in
            if case .waiting = state { script.needed = false }
            if state == .idle { finished.fulfill() }
        }
        script.updater().start(before: status())
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(script.replaceCalls, 1)
    }

    func test_aSecondStartWhileOneRunsIsDropped() {
        let gate = DispatchSemaphore(value: 0)
        let replacing = expectation(description: "the replacement started")
        let finished = expectation(description: "the update finished")
        let script = UpdaterScript(statuses: [], outcomes: [.replaced, .replaced])
        script.onPublish = { if $0 == .idle { finished.fulfill() } }
        let updater = script.updater(replace: { _ in
            replacing.fulfill()
            gate.wait()
        })
        updater.start(before: status())
        wait(for: [replacing], timeout: 5)
        updater.start(before: status())
        gate.signal()
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(script.replaceCalls, 1)
    }

    func test_anAnswerWhileTheOldImageRunsIsARefusal() {
        XCTAssertEqual(
            TermMeshDaemon.inPlaceReplacementOutcome(
                before: status(), after: status(),
                refusal: "2 headless agent(s) are running", appVersion: "0.317.0"
            ),
            .refused("2 headless agent(s) are running")
        )
        XCTAssertEqual(
            TermMeshDaemon.inPlaceReplacementOutcome(
                before: status(), after: nil,
                refusal: "daemon returned no valid JSON response", appVersion: "0.317.0"
            ),
            .notReplaced,
            "a daemon that never answered again is not known to have refused"
        )
    }

    // MARK: - Subscribe-loop watchdog (the one observer of a dead daemon)

    /// Neither an adopted daemon (no Process handle) nor a spawned one (no
    /// termination handler) reports its own death; the subscribe reconnect
    /// loop is the only reliable observer. These pin when that observation
    /// may re-run `startDaemon` — and, just as deliberately, when it must not.
    func test_watchdogRespawnsOnlyAfterSustainedSilence() {
        XCTAssertFalse(TermMeshDaemon.watchdogShouldRespawn(
            consecutiveFailures: TermMeshDaemon.watchdogFailureThreshold - 1,
            runIntended: true, nowNanos: 0, lastRespawnNanos: nil
        ), "a daemon mid-restart is not a dead daemon")
        XCTAssertTrue(TermMeshDaemon.watchdogShouldRespawn(
            consecutiveFailures: TermMeshDaemon.watchdogFailureThreshold,
            runIntended: true, nowNanos: 0, lastRespawnNanos: nil
        ))
    }

    /// The daemon's control socket is gone while it execs the new binary. A
    /// start that spawned into that gap would take the sockets from the new
    /// image, which then closes every shell it was handed.
    func test_noStartSpawnsADaemonWhileOneIsBeingReplaced() {
        var window = TermMeshDaemon.ReplacementWindow()
        XCTAssertFalse(window.blocksSpawn)
        window.begin()
        XCTAssertTrue(window.blocksSpawn, "a missed ping during the exec is not a dead daemon")
        window.end()
        XCTAssertFalse(window.blocksSpawn, "after the replacement a silent daemon is a dead one")
    }

    func test_aStartAfterAStopStillSpawnsDuringAReplacement() {
        var window = TermMeshDaemon.ReplacementWindow()
        window.begin()
        window.daemonStopped()
        XCTAssertFalse(window.blocksSpawn, "Restart Now stopped that daemon and needs its successor")
        XCTAssertTrue(window.isRunning)
        window.end()
        window.begin()
        XCTAssertTrue(window.blocksSpawn, "a stop does not carry over to the next replacement")
    }

    func test_watchdogRespectsADeliberateStop() {
        XCTAssertFalse(TermMeshDaemon.watchdogShouldRespawn(
            consecutiveFailures: 30, runIntended: false,
            nowNanos: 0, lastRespawnNanos: nil
        ), "a Settings stop must stay stopped, however long the socket is silent")
    }

    func test_watchdogDoesNotThrashACrashLoopingDaemon() {
        let interval = TermMeshDaemon.watchdogRespawnIntervalNanos
        XCTAssertFalse(TermMeshDaemon.watchdogShouldRespawn(
            consecutiveFailures: 9, runIntended: true,
            nowNanos: interval - 1, lastRespawnNanos: 0
        ), "inside the interval a failed respawn is not retried on every backoff tick")
        XCTAssertTrue(TermMeshDaemon.watchdogShouldRespawn(
            consecutiveFailures: 9, runIntended: true,
            nowNanos: interval, lastRespawnNanos: 0
        ))
    }
}

/// Context-window usage: the daemon reports the *last* request's occupancy
/// under `context_tokens`, distinct from the lifetime accumulated totals the
/// other fields carry. The panel must show a `%` only when both the current
/// occupancy and the model's limit are known, an absolute count when only the
/// occupancy is known, and hide the element entirely when the CLI cannot
/// report occupancy at all (e.g. Codex omits `context_tokens`).
final class AgentContextUsageTests: XCTestCase {

    func test_knownModelYieldsAContextUsageFraction() {
        let snapshot = AgentUsageSnapshot(
            inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, cacheCreationTokens: 0,
            updatedAt: Date(), model: "claude-sonnet-4-6", contextTokens: 100_000
        )
        // Sonnet 4.6's window is 1M, so 100k is a tenth of it.
        XCTAssertEqual(snapshot.contextUsageFraction ?? -1, 0.1, accuracy: 0.0001)
    }

    /// A model absent from `ModelContextLimits` must not fabricate a
    /// percentage — the panel falls back to showing the raw token count.
    func test_unknownModelYieldsNoFractionEvenWithAKnownContextTokenCount() {
        let snapshot = AgentUsageSnapshot(
            inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, cacheCreationTokens: 0,
            updatedAt: Date(), model: "some-future-model-nobody-has-mapped-yet",
            contextTokens: 100_000
        )
        XCTAssertNil(snapshot.contextUsageFraction)
        XCTAssertEqual(snapshot.contextTokens, 100_000, "the absolute count itself is still known")
    }

    /// No `context_tokens` at all (Codex) must not yield a fraction, and the
    /// panel is expected to hide its badge entirely in that case — verified
    /// here at the data layer the view reads.
    func test_missingContextTokensYieldsNoFraction() {
        let snapshot = AgentUsageSnapshot(
            inputTokens: 10, outputTokens: 5, cacheReadTokens: 0, cacheCreationTokens: 0,
            updatedAt: Date(), model: "claude-sonnet-4-6", contextTokens: nil
        )
        XCTAssertNil(snapshot.contextUsageFraction)
    }

    func test_modelContextLimitsKnowsClaudeButNotUnknownModels() {
        XCTAssertEqual(ModelContextLimits.contextLimit(forModel: "claude-opus-5"), 1_000_000)
        XCTAssertEqual(ModelContextLimits.contextLimit(forModel: "claude-opus-4-6"), 1_000_000)
        XCTAssertEqual(ModelContextLimits.contextLimit(forModel: "claude-sonnet-4-6"), 1_000_000)
        XCTAssertEqual(ModelContextLimits.contextLimit(forModel: "claude-haiku-4-5"), 200_000)
        XCTAssertNil(ModelContextLimits.contextLimit(forModel: "gpt-5-codex"))
        XCTAssertNil(ModelContextLimits.contextLimit(forModel: ""))
    }

    /// A model the table has never heard of must not borrow another entry's
    /// number. Older Claude models and ones released after this file was last
    /// touched both land here, and both would otherwise render a percentage
    /// against a denominator nobody checked.
    func test_modelContextLimitsHasNoCatchAllForUnlistedClaudeModels() {
        XCTAssertNil(ModelContextLimits.contextLimit(forModel: "claude-sonnet-3-5"))
        XCTAssertNil(ModelContextLimits.contextLimit(forModel: "claude-opus-9"))
        XCTAssertNil(ModelContextLimits.contextLimit(forModel: "claude-"))
    }

    /// Longest prefix wins, so adding a shorter family key later cannot
    /// silently take over a model a more specific entry already answers for.
    func test_modelContextLimitsPrefersTheMostSpecificPrefix() {
        XCTAssertEqual(ModelContextLimits.contextLimit(forModel: "claude-haiku-4-5-20260101"), 200_000)
        XCTAssertEqual(ModelContextLimits.contextLimit(forModel: "claude-opus-4-8-preview"), 1_000_000)
    }

    /// `handleAgentUsageTick` must decode the daemon's exact serde field
    /// names — `cache_read_input_tokens` / `cache_creation_input_tokens`, not
    /// the `..._tokens` shorthand a prior version of this handler used, which
    /// silently decoded to zero because the keys never matched.
    @MainActor
    func test_handleAgentUsageTickDecodesExactDaemonFieldNamesIncludingContext() {
        let teamName = "context-usage-decode-\(UUID().uuidString)"
        let payload: [String: Any] = [
            "team_name": teamName,
            "agents": [
                [
                    "name": "explorer",
                    "input_tokens": 40,
                    "output_tokens": 10,
                    "cache_read_input_tokens": 15,
                    "cache_creation_input_tokens": 0,
                    "model": "claude-sonnet-4-6",
                    "context_tokens": 55,
                ]
            ],
        ]
        TermMeshDaemon.shared.handleAgentUsageTick(payload: payload)

        let expectation = expectation(description: "usage applied on main thread")
        DispatchQueue.main.async { expectation.fulfill() }
        wait(for: [expectation], timeout: 2.0)

        let snapshot = TeamDataStore.shared.agentUsage[teamName]?["explorer"]
        XCTAssertEqual(snapshot?.inputTokens, 40)
        XCTAssertEqual(snapshot?.cacheReadTokens, 15)
        XCTAssertEqual(snapshot?.model, "claude-sonnet-4-6")
        XCTAssertEqual(snapshot?.contextTokens, 55)
        XCTAssertEqual(snapshot?.contextUsageFraction ?? -1, 55.0 / 1_000_000.0, accuracy: 0.0000001)
    }

    /// Codex omits `context_tokens` on the wire; the decoded snapshot must
    /// carry `nil`, not `0` — a `0` would render as "0%", a wrong value that
    /// looks like real data instead of an absent one.
    @MainActor
    func test_handleAgentUsageTickLeavesContextTokensNilWhenAbsentFromPayload() {
        let teamName = "context-usage-absent-\(UUID().uuidString)"
        let payload: [String: Any] = [
            "team_name": teamName,
            "agents": [
                [
                    "name": "codex-worker",
                    "input_tokens": 40,
                    "output_tokens": 10,
                    "cache_read_input_tokens": 0,
                    "cache_creation_input_tokens": 0,
                ]
            ],
        ]
        TermMeshDaemon.shared.handleAgentUsageTick(payload: payload)

        let expectation = expectation(description: "usage applied on main thread")
        DispatchQueue.main.async { expectation.fulfill() }
        wait(for: [expectation], timeout: 2.0)

        let snapshot = TeamDataStore.shared.agentUsage[teamName]?["codex-worker"]
        XCTAssertEqual(snapshot?.inputTokens, 40)
        XCTAssertNil(snapshot?.contextTokens)
    }
}

/// The daemon has always been able to serve the peer protocol — `main.rs`
/// starts `peer::serve` when `TERMMESH_PEER_SOCKET` names a path, which is how
/// a Linux peer works at all. On a Mac the app took that role and never set the
/// variable, so the one component that can own a session past a quit was the
/// one not serving the protocol that reaches sessions.
final class DaemonPeerSocketTests: XCTestCase {

    /// Derived from the JSON-RPC socket so a tagged build's isolation is
    /// inherited rather than re-earned. Two apps on one machine handing each
    /// other's daemons the same path is the failure this prevents.
    func test_aTaggedBuildKeepsItsIsolation() {
        XCTAssertEqual(
            TermMeshDaemon.daemonPeerSocketPath(forDaemonSocket: "/tmp/term-meshd-dev-projfix.sock"),
            "/tmp/term-meshd-dev-projfix-peer.sock"
        )
        XCTAssertEqual(
            TermMeshDaemon.daemonPeerSocketPath(forDaemonSocket: "/tmp/term-meshd-dev-other.sock"),
            "/tmp/term-meshd-dev-other-peer.sock"
        )
    }

    /// Distinct from the daemon's own JSON-RPC socket: they are different
    /// protocols, and binding one over the other loses whichever lost the race.
    func test_itNeverCollidesWithTheJSONRPCSocket() {
        for socket in ["/tmp/term-meshd.sock",
                       "/var/folders/x/T/term-meshd.sock",
                       "/tmp/term-meshd-dev-tag.sock"] {
            XCTAssertNotEqual(TermMeshDaemon.daemonPeerSocketPath(forDaemonSocket: socket), socket)
        }
    }

    /// A path without the suffix still yields one path, not a truncation.
    func test_aSocketPathWithoutTheSuffixStillDerives() {
        XCTAssertEqual(
            TermMeshDaemon.daemonPeerSocketPath(forDaemonSocket: "/tmp/term-meshd"),
            "/tmp/term-meshd-peer.sock"
        )
    }
}

/// Naming a session owner is a promise that a client can come back to a session
/// later. The answer must come from runtime readiness, not a preference.
final class SessionHostAdvertisementDecisionTests: XCTestCase {

    /// Advertise only what is actually there. Anything else sends a client to a
    /// socket that will refuse it.
    func test_anOwnerIsNamedOnlyWhileSomethingIsListening() {
        XCTAssertEqual(
            TermMeshDaemon.advertisedSessionHostSocket(
                peerSocketPath: "/tmp/term-meshd-peer.sock",
                isListening: { _ in true }
            ),
            "/tmp/term-meshd-peer.sock"
        )
        XCTAssertEqual(
            TermMeshDaemon.advertisedSessionHostSocket(
                peerSocketPath: "/tmp/term-meshd-peer.sock",
                isListening: { _ in false }
            ),
            ""
        )
    }

    /// The decision is about the daemon, not about this app's settings. An
    /// *adopted* daemon was started by an earlier run whose setting nobody here
    /// can read, so a settings-derived guard is wrong even when it is not a
    /// tautology.
    func test_theAnswerComesFromTheSocketRatherThanASetting() {
        var asked: [String] = []
        _ = TermMeshDaemon.advertisedSessionHostSocket(
            peerSocketPath: "/tmp/term-meshd-dev-tag-peer.sock",
            isListening: { asked.append($0); return false }
        )
        XCTAssertEqual(asked, ["/tmp/term-meshd-dev-tag-peer.sock"])
    }

    /// A socket file outlives an uncleanly killed daemon, so existence is not
    /// the question — `connect` is. Nothing listens on either of these.
    func test_aPathWithNothingBehindItIsNotAnOwner() {
        XCTAssertFalse(
            TermMeshDaemon.isListening(atUnixSocketPath: "/tmp/term-mesh-no-such-socket-\(UUID().uuidString).sock")
        )
        // A regular file exists and still has no listener; the old
        // file-existence check would have called this an owner.
        let regularFile = NSTemporaryDirectory() + "not-a-socket-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: regularFile, contents: Data("x".utf8))
        defer { try? FileManager.default.removeItem(atPath: regularFile) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: regularFile))
        XCTAssertFalse(TermMeshDaemon.isListening(atUnixSocketPath: regularFile))
    }

    /// `sun_path` is a fixed 104-byte buffer, and the copy into it is `strcpy`:
    /// an over-long path would smash the stack rather than fail. Refuse it.
    func test_anOverlongPathIsRefusedRatherThanCopied() {
        XCTAssertFalse(TermMeshDaemon.isListening(atUnixSocketPath: "/" + String(repeating: "a", count: 200)))
        XCTAssertFalse(TermMeshDaemon.isListening(atUnixSocketPath: "term-meshd-peer.sock"))
    }

}

/// A spawn used to empty a daemon log over the cap, erasing the record of why
/// the previous daemon stopped. These run real file-system calls in a private
/// temporary directory, never against /tmp/term-meshd*.log.
final class DaemonLogRotationTests: XCTestCase {
    private var directory: URL!
    private let cap: Int64 = 8

    private var log: String { directory.appendingPathComponent("term-meshd.log").path }
    private var generation: String { log + ".1" }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DaemonLogRotationTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func put(_ text: String, at path: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    private func contents(_ path: String) -> String? {
        FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self) }
    }

    private func inode(_ path: String) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return try XCTUnwrap((attributes[.systemFileNumber] as? NSNumber)?.uint64Value)
    }

    private func inode(fd: Int32) -> UInt64 {
        var info = stat()
        XCTAssertEqual(fstat(fd, &info), 0)
        return UInt64(info.st_ino)
    }

    private func open(_ maxBytes: Int64? = nil) -> TermMeshDaemon.DaemonLogOpen {
        TermMeshDaemon.openDaemonLog(path: log, maxBytes: maxBytes ?? cap)
    }

    private func close(_ result: TermMeshDaemon.DaemonLogOpen) {
        switch result {
        case .appended(let fd), .rotated(let fd, _), .rotationFailed(let fd, _):
            Darwin.close(fd)
        case .openFailed:
            break
        }
    }

    func test_aLogAtTheCapKeepsAppending() throws {
        try put("12345678", at: log)
        let result = open()
        defer { close(result) }
        guard case .appended = result else { return XCTFail("\(result)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: generation))
        XCTAssertEqual(contents(log), "12345678")
    }

    func test_aLogOverTheCapBecomesTheGenerationAndANewFileTakesTheWrites() throws {
        try put("123456789", at: log)
        let result = open()
        defer { close(result) }
        guard case .rotated(let fd, let bytes) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(bytes, 9)
        XCTAssertEqual(contents(generation), "123456789")
        XCTAssertNotEqual(inode(fd: fd), try inode(generation))
        XCTAssertEqual("next".withCString { Darwin.write(fd, $0, 4) }, 4)
        XCTAssertEqual(contents(log), "next")
    }

    func test_anOlderGenerationIsReplaced() throws {
        try put("old", at: generation)
        try put("123456789", at: log)
        let result = open()
        defer { close(result) }
        guard case .rotated = result else { return XCTFail("\(result)") }
        XCTAssertEqual(contents(generation), "123456789")
    }

    func test_aSymlinkAtTheGenerationIsReplacedNotFollowed() throws {
        let target = directory.appendingPathComponent("target").path
        try put("keep", at: target)
        try FileManager.default.createSymbolicLink(atPath: generation, withDestinationPath: target)
        try put("123456789", at: log)
        let result = open()
        defer { close(result) }
        guard case .rotated = result else { return XCTFail("\(result)") }
        XCTAssertEqual(contents(target), "keep")
        let type = try FileManager.default.attributesOfItem(atPath: generation)[.type] as? FileAttributeType
        XCTAssertEqual(type, .typeRegular)
        XCTAssertEqual(contents(generation), "123456789")
    }

    func test_aSymlinkAtTheLogPathIsRefused() throws {
        let target = directory.appendingPathComponent("target").path
        try put("keep", at: target)
        try FileManager.default.createSymbolicLink(atPath: log, withDestinationPath: target)
        let result = open(0)
        defer { close(result) }
        XCTAssertEqual(result, .openFailed(errno: ELOOP))
        XCTAssertFalse(FileManager.default.fileExists(atPath: generation))
        XCTAssertEqual(contents(target), "keep")
    }

    /// Someone else's `.1` in sticky /tmp fails with EPERM, which needs a second
    /// user to reproduce; a directory in the way takes the same failure path.
    func test_aFailedRotationKeepsAppendingWithoutTruncating() throws {
        try FileManager.default.createDirectory(atPath: generation, withIntermediateDirectories: true)
        try put("x", at: generation + "/keep")
        try put("123456789", at: log)
        let result = open()
        defer { close(result) }
        guard case .rotationFailed(let fd, let code) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(code, EISDIR)
        XCTAssertEqual(contents(log), "123456789")
        XCTAssertEqual(inode(fd: fd), try inode(log))
    }

    func test_aFreshLogIsNotRotatedAgain() throws {
        try put("123456789", at: log)
        close(open())
        let generationInode = try inode(generation)
        let second = open()
        defer { close(second) }
        guard case .appended = second else { return XCTFail("\(second)") }
        XCTAssertEqual(try inode(generation), generationInode)
        XCTAssertEqual(contents(generation), "123456789")
    }

    /// Two apps opened the same oversized log; the first rotated while the
    /// second waited for the lock. The second must append to the new log, not
    /// move it over the generation the first just kept.
    func test_aLogAnotherAppAlreadyRotatedIsAppendedTo() throws {
        try put("123456789", at: log)
        let staleFD = Darwin.open(log, O_WRONLY | O_APPEND)
        XCTAssertGreaterThanOrEqual(staleFD, 0)
        XCTAssertEqual(rename(log, generation), 0)
        try put("fresh", at: log)
        let freshInode = try inode(log)

        let result = TermMeshDaemon.rotateDaemonLog(openFD: staleFD, size: 9, path: log)
        defer { close(result) }
        guard case .appended(let fd) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(inode(fd: fd), freshInode)
        XCTAssertEqual(contents(generation), "123456789")
        XCTAssertEqual("+next".withCString { Darwin.write(fd, $0, 5) }, 5)
        XCTAssertEqual(contents(log), "fresh+next")
    }

    /// The descriptor of a failed rotation becomes the daemon's stdout, so a
    /// lock left on it would block every later rotation while the daemon runs.
    func test_aFailedRotationLeavesTheLogUnlocked() throws {
        try FileManager.default.createDirectory(atPath: generation, withIntermediateDirectories: true)
        try put("x", at: generation + "/keep")
        try put("123456789", at: log)
        let result = open()
        defer { close(result) }
        guard case .rotationFailed = result else { return XCTFail("\(result)") }
        let other = Darwin.open(log, O_WRONLY | O_APPEND)
        defer { Darwin.close(other) }
        XCTAssertEqual(flock(other, LOCK_EX | LOCK_NB), 0)
    }
}

/// The compatibility list explains what an old daemon leaves off. It must
/// never turn off what the raw signal still allows: an old daemon that works
/// today keeps working.
final class DaemonCompatibilityTests: XCTestCase {
    /// `SUPPORTED` in `daemon/peer-proto/src/lib.rs` at v0.302.0, the
    /// release jw11's resident daemon runs. It sends no `host_instance_id`.
    private let daemon0302 = PeerCapabilities([
        "ptydata.coalesce.v1", "replay.ring.v1",
        "workspace.control.v1", "workspace.lifecycle.v1", "workspace.list.subscribe.v1",
        "workspace.durable.v1",
        "surface.ensure.v1", "surface.terminate.v1", "surface.ensure-env.v1",
        "surface.agent.v1", "surface.exit.v1", "surface.foreground.v1",
        "host.stats.v1", "grid.snapshot.v1", "host.cli-bin-dirs.v1",
        "team.roster.v1", "team.call.v1", "team.leader.v1",
        "project.presentation.v1", "project.presentation.repair.v1",
        "team.route-file.v1", "surface.transcript.v1",
    ])

    func test_aDaemonAt0302LeavesOffWhatItsReleasePredates() {
        let off = DaemonCompatibility.unavailable(capabilities: daemon0302, hostInstanceID: Data())
        XCTAssertEqual(off.map(\.id), [
            "shell background jobs",
            "agent background jobs",
            "host restart detection",
            "terminal env for your shells",
        ])
    }

    /// Each feature follows its own signal and nothing else: present, it is
    /// on whatever the version; absent, it is off.
    func test_eachFeatureFollowsItsSignalAlone() {
        let all = PeerCapabilities(DaemonCompatibility.peerFeatures.compactMap {
            if case .capability(let name) = $0.signal { return name }
            return nil
        })
        let instance = Data([1, 2, 3])
        XCTAssertTrue(DaemonCompatibility.unavailable(capabilities: all, hostInstanceID: instance).isEmpty)
        for feature in DaemonCompatibility.peerFeatures {
            switch feature.signal {
            case .capability(let name):
                XCTAssertTrue(DaemonCompatibility.isAvailable(feature, capabilities: PeerCapabilities([name])), feature.id)
                XCTAssertFalse(DaemonCompatibility.isAvailable(feature, hostInstanceID: instance), feature.id)
            case .hostInstanceID:
                XCTAssertTrue(DaemonCompatibility.isAvailable(feature, hostInstanceID: instance))
                XCTAssertFalse(DaemonCompatibility.isAvailable(feature, capabilities: all))
            case .imageStartedAt, .replaceBlocker:
                XCTFail("\(feature.id) is a local feature")
            }
        }
    }

    func test_inPlaceUpdateStillFollowsTheImageStartTime() {
        let old = TermMeshDaemon.DaemonStatusSnapshot(
            version: "0.302.0", owner: .unreported, liveProjectSurfaces: 2, pid: 42
        )
        var current = old
        current.imageStartedAtMs = 1
        current.reportsReplaceBlocker = true
        XCTAssertFalse(TermMeshDaemon.supportsInPlaceReplacement(old))
        XCTAssertTrue(TermMeshDaemon.supportsInPlaceReplacement(current))
        XCTAssertEqual(
            DaemonCompatibility.unavailable(status: old).map(\.id),
            ["in-place update", "update refusal cause"]
        )
        XCTAssertTrue(DaemonCompatibility.unavailable(status: current).isEmpty)
        // A dev build's version is missing or does not parse; the signal decides.
        var dev = TermMeshDaemon.DaemonStatusSnapshot(
            version: nil, owner: .unreported, liveProjectSurfaces: nil, pid: 42, imageStartedAtMs: 1
        )
        dev.reportsReplaceBlocker = true
        XCTAssertTrue(TermMeshDaemon.supportsInPlaceReplacement(dev))
        XCTAssertTrue(DaemonCompatibility.unavailable(status: dev).isEmpty)
    }

    /// A refusal is waited out exactly when the daemon reports the field,
    /// `null` included: the retry loop and the list read the same signal.
    func test_refusalsAreWaitedOutOnlyWhereTheDaemonReportsTheirCause() {
        let withField = TermMeshDaemon.daemonStatusSnapshot(
            from: ["version": "0.316.0", "pid": 7, "replace_blocker": NSNull()]
        )
        let withoutField = TermMeshDaemon.daemonStatusSnapshot(from: ["version": "0.316.0", "pid": 7])
        XCTAssertTrue(TermMeshDaemon.InPlaceUpdater.waitsOutRefusals(withField))
        XCTAssertFalse(TermMeshDaemon.InPlaceUpdater.waitsOutRefusals(withoutField))
        XCTAssertFalse(DaemonCompatibility.unavailable(status: withField).map(\.id).contains("update refusal cause"))
        XCTAssertTrue(DaemonCompatibility.unavailable(status: withoutField).map(\.id).contains("update refusal cause"))
    }

    /// The three forms of `replace_blocker` read apart: a reason waits, `null`
    /// reports the field with nothing blocking, and a missing field is a
    /// daemon that cannot say. A value that is not a string still counts as
    /// the field being there.
    func test_eachFormOfTheBlockerFieldReadsApart() {
        let base: [String: Any] = ["version": "0.316.0", "pid": 7]
        let reason = TermMeshDaemon.daemonStatusSnapshot(
            from: base.merging(["replace_blocker": "1 headless agent(s) are running"]) { $1 }
        )
        let null = TermMeshDaemon.daemonStatusSnapshot(from: base.merging(["replace_blocker": NSNull()]) { $1 })
        let missing = TermMeshDaemon.daemonStatusSnapshot(from: base)
        let number = TermMeshDaemon.daemonStatusSnapshot(from: base.merging(["replace_blocker": 3]) { $1 })

        XCTAssertEqual(reason.replaceBlocker, "1 headless agent(s) are running")
        XCTAssertTrue(TermMeshDaemon.InPlaceUpdater.waitsOutRefusals(reason))

        XCTAssertNil(null.replaceBlocker)
        XCTAssertTrue(null.reportsReplaceBlocker)
        XCTAssertTrue(TermMeshDaemon.InPlaceUpdater.waitsOutRefusals(null))

        XCTAssertNil(missing.replaceBlocker)
        XCTAssertFalse(missing.reportsReplaceBlocker)
        XCTAssertFalse(TermMeshDaemon.InPlaceUpdater.waitsOutRefusals(missing))

        XCTAssertNil(number.replaceBlocker)
        XCTAssertTrue(TermMeshDaemon.InPlaceUpdater.waitsOutRefusals(number))
    }

    /// A daemon that answers with a pid but no version still answered: what
    /// its status leaves out is listed. One that sent neither did not.
    func test_aDaemonThatAnsweredWithoutAVersionIsStillJudged() {
        let pidOnly = TermMeshDaemon.daemonStatusSnapshot(from: ["pid": 7])
        XCTAssertNil(pidOnly.version)
        XCTAssertFalse(TermMeshDaemon.supportsInPlaceReplacement(pidOnly))
        XCTAssertEqual(
            DaemonCompatibility.unavailable(status: pidOnly).map(\.id),
            ["in-place update", "update refusal cause"]
        )

        let pidAndImage = TermMeshDaemon.daemonStatusSnapshot(
            from: ["pid": 7, "image_started_at_ms": 1, "replace_blocker": NSNull()]
        )
        XCTAssertTrue(TermMeshDaemon.supportsInPlaceReplacement(pidAndImage))
        XCTAssertTrue(DaemonCompatibility.unavailable(status: pidAndImage).isEmpty)

        let neither = TermMeshDaemon.daemonStatusSnapshot(from: ["uptime_secs": 3])
        XCTAssertTrue(DaemonCompatibility.unavailable(status: neither).isEmpty)
    }

    /// A daemon that did not answer says nothing about what it lacks.
    func test_noAnswerListsNothing() {
        let none = TermMeshDaemon.daemonStatusSnapshot(from: nil)
        XCTAssertTrue(DaemonCompatibility.unavailable(status: none).isEmpty)
        XCTAssertTrue(DaemonCompatibility.unavailable(status: nil).isEmpty)
    }

    func test_theListIsOrderedByRelease() {
        let released = DaemonCompatibility.peerFeatures.compactMap(\.since)
        let parsed = released.map { $0.split(separator: ".").map { Int($0)! } }
        XCTAssertEqual(parsed, parsed.sorted { $0.lexicographicallyPrecedes($1) })
        XCTAssertEqual(Set(DaemonCompatibility.peerFeatures.map(\.id)).count, DaemonCompatibility.peerFeatures.count)
        XCTAssertEqual(DaemonCompatibility.describe([DaemonCompatibility.inPlaceUpdate]), [
            "in-place update (needs a daemon newer than any release yet): an update waits until the daemon's shells end, or a restart ends them",
        ])
    }
}

/// The dashboard sends each watched pid and project path once, so it must
/// notice a new daemon image, which starts with neither.
final class DaemonImageWatchTests: XCTestCase {

    func test_onlyAChangeFromAKnownImageCountsAsAReplacement() {
        var watch = DaemonImageWatch()
        XCTAssertFalse(watch.replaced(by: 100), "the first image seen")
        XCTAssertFalse(watch.replaced(by: 100), "the same image")
        XCTAssertTrue(watch.replaced(by: 200), "a replacement or a restart")
        XCTAssertFalse(watch.replaced(by: 200))
        XCTAssertFalse(watch.replaced(by: nil), "an unread status")
        XCTAssertEqual(watch.imageStartedAtMs, 200, "an unread status keeps the last image")
        XCTAssertTrue(watch.replaced(by: 300))
    }

    func test_theImageIsReadFromTheStatusPayload() {
        XCTAssertEqual(
            DaemonImageWatch.imageStartedAtMs(
                statusJSON: #"{"pid":42,"image_started_at_ms":1796875817755,"version":"0.315.0"}"#
            ),
            1_796_875_817_755
        )
        XCTAssertNil(DaemonImageWatch.imageStartedAtMs(statusJSON: #"{"pid":42}"#), "an older daemon")
        XCTAssertNil(DaemonImageWatch.imageStartedAtMs(statusJSON: nil))
        XCTAssertNil(DaemonImageWatch.imageStartedAtMs(statusJSON: "not json"))
    }

    /// The pids and paths a tracking pass sent, sorted, once the sends that
    /// run off the main thread have arrived.
    private func sent(
        to daemon: ScriptedDaemon,
        count: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> [String] {
        let deadline = Date().addingTimeInterval(5)
        while daemon.calls.count < count, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(daemon.calls.count, count, file: file, line: line)
        return daemon.calls.map { call in
            "\(call.method) \(call.params["pid"].map { "\($0)" } ?? call.params["path"] as? String ?? "")"
        }.sorted()
    }

    @MainActor
    func test_aNewDaemonImageGetsEveryPidAndPathAgain() async {
        let daemon = ScriptedDaemon()
        daemon.acceptsTrackedPIDs = true
        let controller = DashboardController()
        controller.daemon = daemon
        let roots = [UUID(): "/Users/test/project-a"]
        let everything = ["trackPID 41", "trackPID 42", "watchPath /Users/test/project-a"]

        controller.sendTracking(image: 100, descendants: [41, 42], projectRoots: roots)
        let first = await sent(to: daemon, count: 3)
        XCTAssertEqual(first, everything)

        controller.sendTracking(image: 100, descendants: [41, 42], projectRoots: roots)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(daemon.calls.count, 3, "the same image already has them")

        controller.sendTracking(image: 200, descendants: [41, 42], projectRoots: roots)
        let all = await sent(to: daemon, count: 6)
        XCTAssertEqual(all, (everything + everything).sorted(), "a new image gets them again")

        controller.sendTracking(image: nil, descendants: [41, 42], projectRoots: roots)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(daemon.calls.count, 6, "an unread status is not a new image")
    }
}

/// The daemon `events.subscribe` stream's reconnect loop (#1355 L4).
final class DaemonEventSubscriptionTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _kinds: [String] = []
        private var _connected = 0
        private var _failures = 0
        private var _lastID = 0
        private var _peerPIDs: [pid_t?] = []
        func connected(peer: pid_t?) { lock.lock(); _connected += 1; _peerPIDs.append(peer); lock.unlock() }
        var peerPIDs: [pid_t?] { lock.lock(); defer { lock.unlock() }; return _peerPIDs }
        func nextID() -> Int { lock.lock(); defer { lock.unlock() }; _lastID += 1; return _lastID }
        func event(_ kind: String) { lock.lock(); _kinds.append(kind); lock.unlock() }
        func failed() { lock.lock(); _failures += 1; lock.unlock() }
        var kinds: [String] { lock.lock(); defer { lock.unlock() }; return _kinds }
        var connections: Int { lock.lock(); defer { lock.unlock() }; return _connected }
        var failures: Int { lock.lock(); defer { lock.unlock() }; return _failures }
    }

    /// A daemon socket that accepts subscribers, reads each subscribe line,
    /// answers with an ack, and then does what the test asks.
    private final class FakeDaemon: @unchecked Sendable {
        let path: String
        private let listener: Int32
        private let lock = NSLock()
        private var accepted: [Int32] = []
        private var subscribeLines: [String] = []

        init() throws {
            path = "/tmp/tm-sub-\(UUID().uuidString.prefix(8)).sock"
            unlink(path)
            listener = socket(AF_UNIX, SOCK_STREAM, 0)
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: path.utf8CString.count) { dest in
                    for (i, b) in path.utf8CString.enumerated() { dest[i] = b }
                }
            }
            let bound = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0, listen(listener, 8) == 0 else {
                throw NSError(domain: "FakeDaemon", code: Int(errno))
            }
        }

        deinit {
            close(listener)
            lock.lock(); accepted.forEach { close($0) }; lock.unlock()
            unlink(path)
        }

        /// Waits for the next subscriber, reads its subscribe line, sends the
        /// ack, and returns the connection; nil when none comes in `timeout`.
        func acceptSubscriber(timeout: TimeInterval) -> Int32? {
            var pfd = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, Int32(timeout * 1000)) > 0 else { return nil }
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return nil }
            var line = Data()
            var byte: UInt8 = 0
            while read(fd, &byte, 1) == 1, byte != UInt8(ascii: "\n") { line.append(byte) }
            lock.lock()
            accepted.append(fd)
            subscribeLines.append(String(decoding: line, as: UTF8.self))
            lock.unlock()
            send(fd, #"{"id":1,"result":{"subscribed":true}}"#)
            return fd
        }

        /// Accepts the next connection without reading or answering.
        func acceptRaw(timeout: TimeInterval) -> Int32? {
            var pfd = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, Int32(timeout * 1000)) > 0 else { return nil }
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return nil }
            lock.lock(); accepted.append(fd); lock.unlock()
            return fd
        }

        func send(_ fd: Int32, _ line: String) {
            let bytes = Array((line + "\n").utf8)
            _ = bytes.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
        }

        var lines: [String] { lock.lock(); defer { lock.unlock() }; return subscribeLines }

        /// True when the peer closed `fd` within `timeout`.
        func peerClosed(_ fd: Int32, timeout: TimeInterval) -> Bool {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, Int32(timeout * 1000)) > 0 else { return false }
            var byte: UInt8 = 0
            return read(fd, &byte, 1) == 0
        }
    }

    private func subscription(
        _ daemon: FakeDaemon?,
        path: String? = nil,
        recorder: Recorder,
        reconnectPause: Double = 0.05,
        connect: @escaping @Sendable (Int32, String) -> Bool = DaemonEventSubscription.connectUnixSocket
    ) -> DaemonEventSubscription {
        let socketPath = path ?? daemon?.path ?? ""
        return DaemonEventSubscription(
            socketPath: { socketPath },
            nextRequestID: { recorder.nextID() },
            onConnectFailure: { _ in recorder.failed() },
            onConnected: { peer in recorder.connected(peer: peer) },
            onEvent: { kind, _ in recorder.event(kind) },
            backoffSeconds: [0.05],
            reconnectPauseSeconds: reconnectPause,
            connectSocket: connect
        )
    }

    /// The subscribe requests the daemon received, as (id, method).
    private func requests(_ daemon: FakeDaemon) -> [(Int?, String?)] {
        daemon.lines.map { line in
            let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
            return (object?["id"] as? Int, object?["method"] as? String)
        }
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(10_000)
        }
        return condition()
    }

    func testADroppedSubscriptionReconnectsAndReceivesEventsAgain() throws {
        let daemon = try FakeDaemon()
        let recorder = Recorder()
        let stream = subscription(daemon, recorder: recorder)
        stream.start()
        defer { stream.stop() }

        let first = try XCTUnwrap(daemon.acceptSubscriber(timeout: 5), "no first subscriber")
        daemon.send(first, #"{"kind":"agent_usage_tick","n":1}"#)
        XCTAssertTrue(waitUntil { recorder.kinds == ["agent_usage_tick"] }, "\(recorder.kinds)")
        close(first)  // the daemon went away

        let second = try XCTUnwrap(daemon.acceptSubscriber(timeout: 5), "no reconnect")
        daemon.send(second, #"{"kind":"xk_run","n":2}"#)
        XCTAssertTrue(
            waitUntil { recorder.kinds == ["agent_usage_tick", "xk_run"] }, "\(recorder.kinds)"
        )
        XCTAssertEqual(recorder.connections, 2)
        // Each connection subscribes again, with its own request id.
        let sent = requests(daemon)
        XCTAssertEqual(sent.map(\.0), [1, 2], "\(daemon.lines)")
        XCTAssertEqual(sent.map(\.1), ["events.subscribe", "events.subscribe"], "\(daemon.lines)")
    }

    func testStopEndsAnIdleConnectionAndDoesNotReconnect() throws {
        let daemon = try FakeDaemon()
        let recorder = Recorder()
        let stream = subscription(daemon, recorder: recorder)
        stream.start()
        let connection = try XCTUnwrap(daemon.acceptSubscriber(timeout: 5))
        // An event read and handled puts the loop back in a blocking read;
        // the pause lets it get there, so stop meets a read that cancellation
        // alone cannot end (a stop before the read exits on its own).
        daemon.send(connection, #"{"kind":"keepalive"}"#)
        XCTAssertTrue(waitUntil { recorder.kinds == ["keepalive"] })
        usleep(300_000)
        XCTAssertFalse(daemon.peerClosed(connection, timeout: 0), "closed before stop")

        stream.stop()
        XCTAssertTrue(daemon.peerClosed(connection, timeout: 2), "stop left the connection open")
        XCTAssertNil(daemon.acceptSubscriber(timeout: 0.5), "reconnected after stop")
        XCTAssertEqual(recorder.connections, 1)
    }

    func testStopEndsTheRetriesWhileTheDaemonIsDown() throws {
        let recorder = Recorder()
        let missing = "/tmp/tm-sub-missing-\(UUID().uuidString.prefix(8)).sock"
        let stream = subscription(nil, path: missing, recorder: recorder)
        stream.start()
        XCTAssertTrue(waitUntil { recorder.failures >= 2 }, "no retries: \(recorder.failures)")
        stream.stop()
        usleep(150_000)  // a retry already sleeping may report once more
        let settled = recorder.failures
        usleep(400_000)
        XCTAssertEqual(recorder.failures, settled, "kept retrying after stop")
    }

    /// A stop while connect is still running reaches the socket and leaves
    /// no trace of the connection: no subscribe request, no onConnected
    /// (#1364 L2, L3).
    func testStopDuringConnectShutsTheSocketAndSkipsTheConnectSideEffects() throws {
        let daemon = try FakeDaemon()
        let recorder = Recorder()
        let inConnect = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let stream = subscription(daemon, recorder: recorder) { fd, path in
            let connected = DaemonEventSubscription.connectUnixSocket(fd, path)
            inConnect.signal()
            release.wait()  // the connect that does not return yet
            return connected
        }
        stream.start()
        XCTAssertEqual(inConnect.wait(timeout: .now() + 5), .success, "connect never started")
        let accepted = try XCTUnwrap(daemon.acceptRaw(timeout: 5))

        stream.stop()
        XCTAssertTrue(daemon.peerClosed(accepted, timeout: 2), "stop did not reach the connecting socket")
        release.signal()

        usleep(300_000)
        XCTAssertEqual(recorder.connections, 0, "onConnected ran after stop")
        XCTAssertNil(daemon.acceptRaw(timeout: 0.3), "reconnected after stop")
    }

    /// After the loop closed its connection, stop must not shut down the
    /// descriptor number, which the system may already have given to an
    /// unrelated socket (#1364 L4).
    func testStopAfterTheConnectionClosedLeavesAReusedDescriptorAlone() throws {
        let daemon = try FakeDaemon()
        let recorder = Recorder()
        let lastFD = OSAllocatedUnfairLock<Int32>(initialState: -1)
        let stream = subscription(daemon, recorder: recorder, reconnectPause: 30) { fd, path in
            lastFD.withLock { $0 = fd }
            return DaemonEventSubscription.connectUnixSocket(fd, path)
        }
        stream.start()
        defer { stream.stop() }
        let connection = try XCTUnwrap(daemon.acceptSubscriber(timeout: 5))
        XCTAssertTrue(waitUntil { recorder.connections == 1 })
        let number = lastFD.withLock { $0 }

        close(connection)  // the daemon went away; the loop now pauses 30 s
        XCTAssertTrue(
            waitUntil { fcntl(number, F_GETFD) == -1 && errno == EBADF },
            "the loop did not close its descriptor"
        )

        // Take the freed number for an unrelated socket pair.
        var pair: [Int32] = [-1, -1]
        var held: [Int32] = []
        defer { (pair + held).filter { $0 >= 0 }.forEach { close($0) } }
        for _ in 0..<8 {
            var fds: [Int32] = [-1, -1]
            XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
            if fds.contains(number) {
                pair = fds
                break
            }
            held += fds
        }
        try XCTSkipUnless(pair.contains(number), "another thread took descriptor \(number)")

        stream.stop()

        let other = pair[0] == number ? pair[1] : pair[0]
        var byte: UInt8 = 0x41
        XCTAssertEqual(write(other, &byte, 1), 1)
        var pfd = pollfd(fd: number, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&pfd, 1, 1000), 1)
        var got: UInt8 = 0
        XCTAssertEqual(read(number, &got, 1), 1, "stop shut down the reused descriptor")
        XCTAssertEqual(got, 0x41)
        byte = 0x42
        XCTAssertEqual(write(number, &byte, 1), 1, "stop shut down the reused descriptor")
    }

    /// The connection reports the process on the other end, so the app can
    /// trust the daemon it is actually connected to as an ancestor of its
    /// panes' processes, whichever way it found that daemon.
    func testConnectReportsThePeerProcessOfTheDaemonSocket() throws {
        let daemon = try FakeDaemon()
        let recorder = Recorder()
        let stream = subscription(daemon, recorder: recorder)
        stream.start()
        defer { stream.stop() }
        _ = try XCTUnwrap(daemon.acceptSubscriber(timeout: 5))
        XCTAssertTrue(waitUntil { recorder.connections == 1 })
        // The fake daemon listens in this test process.
        XCTAssertEqual(recorder.peerPIDs, [getpid()])
    }

    /// A connection whose peer could not be read clears the trust instead
    /// of keeping the previous daemon's pid.
    func testTrustedDaemonPidFollowsTheConnectedPeerAndClearsWithoutOne() {
        XCTAssertEqual(TermMeshDaemon.trustedDaemonPid(afterConnectingTo: 4242), 4242)
        XCTAssertEqual(TermMeshDaemon.trustedDaemonPid(afterConnectingTo: nil), 0)
        XCTAssertEqual(TermMeshDaemon.trustedDaemonPid(afterConnectingTo: 0), 0)
        XCTAssertEqual(TermMeshDaemon.trustedDaemonPid(afterConnectingTo: -1), 0)
    }
}
