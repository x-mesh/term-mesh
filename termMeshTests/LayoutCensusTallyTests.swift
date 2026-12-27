import AppKit
import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

@MainActor
final class LayoutCensusTallyTests: XCTestCase {
    private final class FakeTerminalHost: NSView {}

    private func walk(
        _ root: NSView,
        windowKey: String = "1:NSWindow",
        budget: Int = 20_000,
        into tally: inout LayoutCensusTally
    ) -> Int {
        var remaining = budget
        LayoutCensusTally.walk(
            root: root,
            windowKey: windowKey,
            budget: &remaining,
            into: &tally,
            isTerminalHost: { $0 is FakeTerminalHost }
        )
        return remaining
    }

    func testCountsViewsDepthAndConstraints() {
        let root = NSView()
        let child = NSView()
        let grandchild = NSView()
        root.addSubview(child)
        child.addSubview(grandchild)
        child.addConstraint(grandchild.widthAnchor.constraint(equalToConstant: 10))
        child.addConstraint(grandchild.heightAnchor.constraint(equalToConstant: 10))

        var tally = LayoutCensusTally()
        _ = walk(root, into: &tally)

        XCTAssertEqual(tally.views, 3)
        XCTAssertEqual(tally.maxDepth, 2)
        XCTAssertEqual(tally.constraints, 2)
        XCTAssertEqual(tally.hiddenSubtreeViews, 0)
    }

    func testHiddenAncestorMarksWholeSubtreeAndItsTerminals() {
        let root = NSView()
        let hiddenContainer = NSView()
        hiddenContainer.isHidden = true
        let hiddenTerminal = FakeTerminalHost()
        let hiddenLeaf = NSView()
        hiddenTerminal.addSubview(hiddenLeaf)
        hiddenContainer.addSubview(hiddenTerminal)
        let visibleTerminal = FakeTerminalHost()
        root.addSubview(hiddenContainer)
        root.addSubview(visibleTerminal)

        var tally = LayoutCensusTally()
        _ = walk(root, into: &tally)

        XCTAssertEqual(tally.views, 5)
        // The hidden container, the terminal inside it, and that terminal's child.
        XCTAssertEqual(tally.hiddenSubtreeViews, 3)
        XCTAssertEqual(tally.terminalHosts, 2)
        XCTAssertEqual(tally.hiddenTerminalHosts, 1)
    }

    func testViewsAreCountedPerWindowKey() {
        let first = NSView()
        first.addSubview(NSView())
        let second = NSView()

        var tally = LayoutCensusTally()
        _ = walk(first, windowKey: "10:NSWindow", into: &tally)
        _ = walk(second, windowKey: "11:NSPanel", into: &tally)

        XCTAssertEqual(tally.viewsByWindow, ["10:NSWindow": 2, "11:NSPanel": 1])
        XCTAssertEqual(tally.contextFields()["views_by_window"] as? String, "10:NSWindow=2 11:NSPanel=1")
    }

    func testBudgetStopsTheWalk() {
        let root = NSView()
        for _ in 0..<10 { root.addSubview(NSView()) }

        var tally = LayoutCensusTally()
        let remaining = walk(root, budget: 4, into: &tally)

        XCTAssertEqual(tally.views, 4)
        XCTAssertEqual(remaining, 0)
    }

    func testTopEntriesOrderLargestFirstThenByKey() {
        let counts = ["b": 5, "a": 5, "c": 9, "d": 1]
        XCTAssertEqual(LayoutCensusTally.topEntries(counts, limit: 3), "c=9 a=5 b=5")
        XCTAssertEqual(LayoutCensusTally.topEntries([:], limit: 3), "")
    }

    func testContextFieldsReportNoneForEmptyTallies() {
        let fields = LayoutCensusTally().contextFields()
        XCTAssertEqual(fields["top_hosts"] as? String, "none")
        XCTAssertEqual(fields["views_by_window"] as? String, "none")
        XCTAssertEqual(fields["hidden_subtree_views"] as? Int, 0)
    }

    func testPortalFieldsCarryTerminalCounts() {
        let portalHost = NSView()
        let hidden = FakeTerminalHost()
        hidden.isHidden = true
        hidden.addSubview(NSView())
        portalHost.addSubview(hidden)
        portalHost.addSubview(FakeTerminalHost())

        var tally = LayoutCensusTally()
        _ = walk(portalHost, windowKey: "portal", into: &tally)
        let fields = tally.portalFields(entries: 3, truncated: false)

        XCTAssertEqual(fields["portal_entries"] as? Int, 3)
        XCTAssertEqual(fields["portal_views"] as? Int, 4)
        XCTAssertEqual(fields["portal_terminals"] as? Int, 2)
        XCTAssertEqual(fields["portal_terminals_hidden"] as? Int, 1)
        XCTAssertEqual(fields["portal_hidden_subtree_views"] as? Int, 2)
        XCTAssertEqual(fields["portal_truncated"] as? Bool, false)
    }

    func testScreenSummaryListsEachScale() {
        let summary = LayoutCensusTally.screenSummary(scales: [2, 1], appActive: false)
        XCTAssertEqual(summary["screens"] as? Int, 2)
        XCTAssertEqual(summary["scales"] as? String, "2.0,1.0")
        XCTAssertEqual(summary["app_active"] as? Bool, false)
    }

    func testWorkspaceCountsSumAcrossWindows() {
        var counts = LayoutCensusWorkspaceCounts()
        counts.add(workspaces: 3, mountedWorkspaces: 2, panes: 5, surfaces: 7)
        counts.add(workspaces: 1, mountedWorkspaces: 1, panes: 1, surfaces: 2)

        let fields = counts.contextFields()
        XCTAssertEqual(fields["workspaces"] as? Int, 4)
        XCTAssertEqual(fields["mounted_workspaces"] as? Int, 3)
        XCTAssertEqual(fields["panes"] as? Int, 6)
        XCTAssertEqual(fields["surfaces"] as? Int, 9)
    }

    func testTaskBoardCountsCoverEveryBoardAndSeparateFinishedTasks() throws {
        let store = TeamDataStore.shared
        let small = "census-small-\(UUID().uuidString)"
        let large = "census-large-\(UUID().uuidString)"
        let before = store.taskBoardCounts()
        defer { [small, large].forEach { store.unregisterTeam($0) } }
        for (team, count) in [(small, 1), (large, before.largestBoard + 2)] {
            store.registerTeam(team, agents: [.init(name: "executor", instanceId: nil)])
            for index in 0..<count {
                _ = try XCTUnwrap(store.createTask(teamName: team, title: "task \(index)", assignee: "executor"))
            }
        }
        let done = try XCTUnwrap(store.listTasks(teamName: large).first)
        _ = try XCTUnwrap(store.updateTask(teamName: large, taskId: done.id, status: "completed"))

        let counts = store.taskBoardCounts()
        XCTAssertEqual(counts.boards, before.boards + 2)
        XCTAssertEqual(counts.tasks, before.tasks + before.largestBoard + 3)
        XCTAssertEqual(counts.finished, before.finished + 1)
        XCTAssertEqual(counts.largestBoard, before.largestBoard + 2)

        let fields = counts.contextFields()
        XCTAssertEqual(fields["team_tasks"] as? Int, counts.tasks)
        XCTAssertEqual(fields["team_tasks_finished"] as? Int, counts.finished)
        XCTAssertEqual(fields["team_tasks_largest_board"] as? Int, counts.largestBoard)
        XCTAssertEqual(fields["team_task_boards"] as? Int, counts.boards)
    }
}

/// TERM-MESH-KD: a fault in a program run from a pane reached the app's Sentry handler.
final class InheritedExceptionPortsTests: XCTestCase {
    func testTheRunningAppHasNoExceptionPortForChildrenToInherit() throws {
        try XCTSkipIf(InheritedExceptionPorts.isBeingTraced, "The debugger owns the exception ports")
        XCTAssertEqual(try registeredPorts(), [])
    }

    func testClearRemovesARegisteredPort() throws {
        try XCTSkipIf(InheritedExceptionPorts.isBeingTraced, "The debugger owns the exception ports")
        var port = mach_port_t(MACH_PORT_NULL)
        XCTAssertEqual(mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &port), KERN_SUCCESS)
        defer { mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_RECEIVE, -1) }
        XCTAssertEqual(
            mach_port_insert_right(mach_task_self_, port, port, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)),
            KERN_SUCCESS
        )
        let behavior = exception_behavior_t(bitPattern: UInt32(EXCEPTION_DEFAULT) | UInt32(MACH_EXCEPTION_CODES))
        XCTAssertEqual(
            task_set_exception_ports(mach_task_self_, InheritedExceptionPorts.mask, port, behavior, THREAD_STATE_NONE),
            KERN_SUCCESS
        )
        XCTAssertEqual(try registeredPorts(), [port])

        XCTAssertEqual(InheritedExceptionPorts.clear(), KERN_SUCCESS)

        XCTAssertEqual(try registeredPorts(), [])
    }

    private func registeredPorts() throws -> [mach_port_t] {
        let capacity = 32
        var count = mach_msg_type_number_t(capacity)
        var masks = [exception_mask_t](repeating: 0, count: capacity)
        var ports = [mach_port_t](repeating: 0, count: capacity)
        var behaviors = [exception_behavior_t](repeating: 0, count: capacity)
        var flavors = [thread_state_flavor_t](repeating: 0, count: capacity)
        let result = task_get_exception_ports(
            mach_task_self_, InheritedExceptionPorts.mask, &masks, &count, &ports, &behaviors, &flavors
        )
        XCTAssertEqual(result, KERN_SUCCESS)
        return ports.prefix(Int(count)).filter { $0 != mach_port_t(MACH_PORT_NULL) }
    }
}

final class HangPowerStateTests: XCTestCase {
    func testWakeFieldsReportTheAgeOfTheLastWake() {
        let wake = Date(timeIntervalSince1970: 1_000)
        let fields = HangPowerState.wakeFields(wakeTime: wake, now: Date(timeIntervalSince1970: 1_012.4))
        XCTAssertEqual(fields["seconds_since_wake"] as? Int, 12)
        XCTAssertEqual(fields["slept_since_boot"] as? Bool, true)
    }

    func testAMacThatNeverSleptReportsNoWakeAge() {
        XCTAssertNil(HangPowerState.wakeDate(from: timeval(tv_sec: 0, tv_usec: 0)))
        let fields = HangPowerState.wakeFields(wakeTime: nil, now: Date())
        XCTAssertEqual(fields["slept_since_boot"] as? Bool, false)
        XCTAssertNil(fields["seconds_since_wake"])
    }

    func testLastWakeTimeMatchesTheKernelValue() throws {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/sysctl")
        process.arguments = ["-n", "kern.waketime"]
        process.standardOutput = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let match = try XCTUnwrap(output.firstMatch(of: /sec = (\d+)/), output)
        let kernelSeconds = try XCTUnwrap(Int(match.1))
        XCTAssertEqual(HangPowerState.lastWakeTime().map { Int($0.timeIntervalSince1970) } ?? 0, kernelSeconds)
    }

    func testCapabilitiesWithoutGraphicsAreNotAFullWake() {
        XCTAssertEqual(HangPowerState.capabilityFields(15)["full_wake"] as? Bool, true)
        XCTAssertEqual(HangPowerState.capabilityFields(9)["full_wake"] as? Bool, false)
        XCTAssertEqual(HangPowerState.capabilityFields(9)["system_capabilities"] as? Int, 9)
        XCTAssertTrue(HangPowerState.capabilityFields(nil).isEmpty)
    }

    func testAnAwakeMacReportsItsCapabilities() throws {
        let capabilities = try XCTUnwrap(HangPowerState.systemCapabilities())
        XCTAssertNotEqual(capabilities & 1, 0, "the CPU runs this test, so its bit must be set")
    }
}
