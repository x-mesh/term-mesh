import XCTest
import CoreGraphics

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class CommandPaletteSwitcherModelTests: XCTestCase {
    private let studio = CommandPaletteSwitcherHost(key: "ssh:studio:/tmp/s.sock", label: "mac-studio")
    private let server = CommandPaletteSwitcherHost(key: "ssh:server:/tmp/s.sock", label: "jw-server")

    private func pane(_ id: UUID = UUID(), title: String = "Terminal", directory: String? = nil, host: CommandPaletteSwitcherHost = .local) -> CommandPaletteSwitcherPaneInput {
        CommandPaletteSwitcherPaneInput(
            panelId: id,
            commandId: "switcher.surface.\(id.uuidString)",
            title: title,
            directory: directory,
            branch: nil,
            ports: [],
            host: host,
            isBrowser: false
        )
    }

    private func workspace(
        _ name: String,
        panes: [CommandPaletteSwitcherPaneInput],
        current: Bool = false,
        mirror: CommandPaletteSwitcherHost? = nil
    ) -> CommandPaletteSwitcherWorkspaceInput {
        let id = UUID()
        return CommandPaletteSwitcherWorkspaceInput(
            workspaceId: id,
            commandId: "switcher.workspace.\(id.uuidString)",
            name: name,
            isCurrent: current,
            windowLabel: nil,
            mirrorHost: mirror,
            panes: panes,
            layout: nil
        )
    }

    func testLayoutCellsFollowSplitOrientationAndDivider() {
        let left = UUID(), top = UUID(), bottom = UUID()
        let node = CommandPaletteSwitcherLayoutNode.split(
            sideBySide: true,
            position: 0.25,
            first: .pane(panelIds: [left], selectedPanelId: left),
            second: .split(
                sideBySide: false,
                position: 0.5,
                first: .pane(panelIds: [top], selectedPanelId: top),
                second: .pane(panelIds: [bottom], selectedPanelId: bottom)
            )
        )
        let cells = CommandPaletteSwitcherLayout.cells(for: node)
        XCTAssertEqual(cells.map(\.rect), [
            CGRect(x: 0, y: 0, width: 0.25, height: 1),
            CGRect(x: 0.25, y: 0, width: 0.75, height: 0.5),
            CGRect(x: 0.25, y: 0.5, width: 0.75, height: 0.5)
        ])
        XCTAssertEqual(cells.map(\.panelIds), [[left], [top], [bottom]])
    }

    func testOneCellCanHoldSeveralTabs() {
        let a = UUID(), b = UUID()
        let cells = CommandPaletteSwitcherLayout.cells(for: .pane(panelIds: [a, b], selectedPanelId: b))
        XCTAssertEqual(cells.count, 1)
        XCTAssertEqual(cells[0].panelIds, [a, b])
        XCTAssertEqual(cells[0].selectedPanelId, b)
    }

    func testGenericTitleFallsBackToLastTwoDirectoryComponents() {
        let home = "/Users/me"
        XCTAssertEqual(
            CommandPaletteSwitcherModel.paneLabel(title: "Terminal", host: .local, directory: "/Users/me/work/project/term-mesh", homeDirectory: home).label,
            "project/term-mesh"
        )
        XCTAssertEqual(CommandPaletteSwitcherModel.paneLabel(title: "zsh", host: .local, directory: "/Users/me", homeDirectory: home).label, "~")
        XCTAssertEqual(CommandPaletteSwitcherModel.paneLabel(title: "zsh", host: .local, directory: "/root", homeDirectory: home).label, "/root")
        let named = CommandPaletteSwitcherModel.paneLabel(title: "vim notes", host: .local, directory: "/tmp", homeDirectory: home)
        XCTAssertEqual(named.label, "vim notes")
        XCTAssertFalse(named.generic)
    }

    func testRemoteHostSuffixIsStrippedFromLabel() {
        let label = CommandPaletteSwitcherModel.paneLabel(title: "claude ⌁ mac-studio", host: studio, directory: nil, homeDirectory: "/Users/me")
        XCTAssertEqual(label.label, "claude")
        let generic = CommandPaletteSwitcherModel.paneLabel(title: "Terminal ⌁ mac-studio", host: studio, directory: "/srv/app/api", homeDirectory: "/Users/me")
        XCTAssertEqual(generic.label, "app/api")
    }

    func testWorkspaceHostResolution() {
        XCTAssertEqual(CommandPaletteSwitcherModel.workspaceHost(mirrorHost: server, paneHosts: [.local]), server)
        XCTAssertEqual(CommandPaletteSwitcherModel.workspaceHost(mirrorHost: nil, paneHosts: [studio, studio]), studio)
        XCTAssertEqual(CommandPaletteSwitcherModel.workspaceHost(mirrorHost: nil, paneHosts: [studio, .local]), .local)
        XCTAssertEqual(CommandPaletteSwitcherModel.workspaceHost(mirrorHost: nil, paneHosts: [studio, server]), .local)
        XCTAssertEqual(CommandPaletteSwitcherModel.workspaceHost(mirrorHost: nil, paneHosts: []), .local)
    }

    func testEmptyQueryKeepsInputOrder() {
        let first = workspace("alpha", panes: [pane()], current: true)
        let second = workspace("beta", panes: [pane()])
        let groups = CommandPaletteSwitcherModel.groups(
            workspaces: [first, second],
            rankedCommandIds: [second.commandId, first.commandId],
            queryIsEmpty: true,
            homeDirectory: ""
        )
        XCTAssertEqual(groups.map(\.name), ["alpha", "beta"])
        XCTAssertTrue(groups.allSatisfy { $0.matchedPanes.isEmpty })
    }

    func testQueryOrdersGroupsByBestHitAndLandsOnMatchedPane() {
        let matchedPane = pane(title: "server logs")
        let first = workspace("alpha", panes: [pane(), pane()])
        let second = workspace("beta", panes: [pane(), matchedPane])
        let groups = CommandPaletteSwitcherModel.groups(
            workspaces: [first, second],
            rankedCommandIds: [matchedPane.commandId, first.commandId],
            queryIsEmpty: false,
            homeDirectory: ""
        )
        XCTAssertEqual(groups.map(\.name), ["beta", "alpha"])
        XCTAssertEqual(groups[0].bestPaneId, matchedPane.panelId)
        XCTAssertFalse(groups[0].workspaceMatches)
        XCTAssertTrue(groups[1].workspaceMatches)
        XCTAssertNil(groups[1].bestPaneId)
        XCTAssertEqual(CommandPaletteSwitcherModel.defaultPaneCursor(for: groups[0]), 1)
    }

    func testUnmatchedWorkspacesAreDropped() {
        let first = workspace("alpha", panes: [pane()])
        let second = workspace("beta", panes: [pane()])
        let groups = CommandPaletteSwitcherModel.groups(
            workspaces: [first, second],
            rankedCommandIds: [second.commandId],
            queryIsEmpty: false,
            homeDirectory: ""
        )
        XCTAssertEqual(groups.map(\.name), ["beta"])
    }

    func testRowsPerStyle() {
        let input = workspace("alpha", panes: [pane(), pane()], current: true)
        let groups = CommandPaletteSwitcherModel.groups(workspaces: [input], rankedCommandIds: [], queryIsEmpty: true, homeDirectory: "")
        let hosts = CommandPaletteSwitcherModel.hosts(in: [input])
        func kinds(_ style: CommandPaletteSwitcherStyle) -> [String] {
            CommandPaletteSwitcherModel.rows(
                groups: groups,
                hosts: hosts,
                options: CommandPaletteSwitcherRowOptions(style: style, grouping: .workspace, hostScope: nil, queryIsEmpty: true)
            ).map { row in
                switch row.kind {
                case .host: return "host"
                case .groupHeader: return "header"
                case .workspace: return "ws"
                case .wholeWorkspace: return "whole"
                case .pane: return "pane"
                }
            }
        }
        XCTAssertEqual(kinds(.layoutMap), ["ws"])
        XCTAssertEqual(kinds(.tree), ["ws", "pane", "pane"])
        XCTAssertEqual(kinds(.preview), ["header", "whole", "pane", "pane"])
        XCTAssertEqual(kinds(.hostScopes), ["ws", "pane", "pane"])
    }

    func testHostGroupingAddsHeadersInLocalFirstOrder() {
        let local = workspace("local", panes: [pane()])
        let remote = workspace("remote", panes: [pane(host: studio)])
        let inputs = [remote, local]
        let groups = CommandPaletteSwitcherModel.groups(workspaces: inputs, rankedCommandIds: [], queryIsEmpty: true, homeDirectory: "")
        let rows = CommandPaletteSwitcherModel.rows(
            groups: groups,
            hosts: CommandPaletteSwitcherModel.hosts(in: inputs),
            options: CommandPaletteSwitcherRowOptions(style: .layoutMap, grouping: .host, hostScope: nil, queryIsEmpty: true)
        )
        XCTAssertEqual(rows.map(\.id), [
            "host:local",
            "ws:\(local.workspaceId.uuidString)",
            "host:\(studio.key)",
            "ws:\(remote.workspaceId.uuidString)"
        ])
        let initial = CommandPaletteSwitcherModel.initialSelection(rows: rows, groups: groups, topCommandId: nil, hostsMatchingQuery: [])
        XCTAssertEqual(initial, "ws:\(local.workspaceId.uuidString)")
    }

    /// With only this Mac's workspaces there is no other host to tell
    /// apart, so the "This Mac" header is left out.
    func testHostGroupingOmitsTheHeaderWhenOnlyThisMacIsShown() {
        let first = workspace("first", panes: [pane()])
        let second = workspace("second", panes: [pane()])
        let inputs = [first, second]
        let groups = CommandPaletteSwitcherModel.groups(workspaces: inputs, rankedCommandIds: [], queryIsEmpty: true, homeDirectory: "")
        let rows = CommandPaletteSwitcherModel.rows(
            groups: groups,
            hosts: CommandPaletteSwitcherModel.hosts(in: inputs),
            options: CommandPaletteSwitcherRowOptions(style: .layoutMap, grouping: .host, hostScope: nil, queryIsEmpty: true)
        )
        XCTAssertEqual(rows.map(\.id), [
            "ws:\(first.workspaceId.uuidString)",
            "ws:\(second.workspaceId.uuidString)"
        ])
    }

    /// A query that names this Mac keeps its header: that row is the match,
    /// even when no local workspace matches as well.
    func testHostGroupingKeepsThisMacsHeaderWhenTheQueryNamesIt() {
        let groups = CommandPaletteSwitcherModel.groups(workspaces: [], rankedCommandIds: [], queryIsEmpty: false, homeDirectory: "")
        let rows = CommandPaletteSwitcherModel.rows(
            groups: groups,
            hosts: [CommandPaletteSwitcherHost.local],
            options: CommandPaletteSwitcherRowOptions(
                style: .hostScopes, grouping: .host, hostScope: nil, queryIsEmpty: false,
                hostsMatchingQuery: [CommandPaletteSwitcherHost.localKey]
            )
        )
        XCTAssertEqual(rows.map(\.id), ["host:\(CommandPaletteSwitcherHost.localKey)"])
    }

    func testHostScopeFiltersWorkspaces() {
        let local = workspace("local", panes: [pane()])
        let remote = workspace("remote", panes: [pane(host: studio)])
        let groups = CommandPaletteSwitcherModel.groups(workspaces: [local, remote], rankedCommandIds: [], queryIsEmpty: true, homeDirectory: "")
        let rows = CommandPaletteSwitcherModel.rows(
            groups: groups,
            hosts: CommandPaletteSwitcherModel.hosts(in: [local, remote]),
            options: CommandPaletteSwitcherRowOptions(style: .tree, grouping: .host, hostScope: studio.key, queryIsEmpty: true)
        )
        XCTAssertEqual(rows.map(\.id), ["ws:\(remote.workspaceId.uuidString)", "pane:\(remote.panes[0].panelId.uuidString)"])
    }

    func testMoveSkipsHeadersAndClamps() {
        let input = workspace("alpha", panes: [pane()])
        let groups = CommandPaletteSwitcherModel.groups(workspaces: [input], rankedCommandIds: [], queryIsEmpty: true, homeDirectory: "")
        let rows = CommandPaletteSwitcherModel.rows(
            groups: groups,
            hosts: [.local],
            options: CommandPaletteSwitcherRowOptions(style: .preview, grouping: .workspace, hostScope: nil, queryIsEmpty: true)
        )
        let selectable = rows.filter(\.isSelectable).map(\.id)
        XCTAssertEqual(CommandPaletteSwitcherModel.move(selection: nil, by: 1, in: rows), selectable.first)
        XCTAssertEqual(CommandPaletteSwitcherModel.move(selection: selectable[0], by: -1, in: rows, wraps: false), selectable[0])
        XCTAssertEqual(CommandPaletteSwitcherModel.move(selection: selectable.last, by: 1, in: rows, wraps: true), selectable[0])
    }

    func testPaneCursorCyclesThroughWholeWorkspace() {
        XCTAssertEqual(CommandPaletteSwitcherModel.cyclePaneCursor(-1, paneCount: 2, forward: true), 0)
        XCTAssertEqual(CommandPaletteSwitcherModel.cyclePaneCursor(1, paneCount: 2, forward: true), -1)
        XCTAssertEqual(CommandPaletteSwitcherModel.cyclePaneCursor(-1, paneCount: 2, forward: false), 1)
    }

    func testHostColorIndexIsStable() {
        XCTAssertEqual(studio.colorIndex, CommandPaletteSwitcherHost(key: studio.key, label: "renamed").colorIndex)
    }

    func testPreviewTailDropsBlankEdgesAndTrailingSpaces() {
        let text = "\n\nfirst   \n\nsecond\nthird  \n\n   \n"
        XCTAssertEqual(CommandPaletteSwitcherModel.previewTail(text, maxLines: 10), ["first", "", "second", "third"])
        XCTAssertEqual(CommandPaletteSwitcherModel.previewTail(text, maxLines: 2), ["second", "third"])
        XCTAssertEqual(CommandPaletteSwitcherModel.previewTail("   \n\n", maxLines: 5), [])
    }

    func testPreviewPanePrefersFocusedTerminalAndSkipsBrowsers() {
        let browser = UUID()
        let first = UUID()
        let focused = UUID()
        func group(focus: UUID?) -> CommandPaletteSwitcherGroup {
            let panes = [(browser, true), (first, false), (focused, false)].map { id, isBrowser in
                CommandPaletteSwitcherPane(id: id, commandId: "c", label: "p", isGenericTitle: false, title: "p", directory: nil, branch: nil, ports: [], host: .local, isBrowser: isBrowser, isMatch: false)
            }
            return CommandPaletteSwitcherGroup(id: UUID(), commandId: "w", name: "w", isCurrent: false, windowLabel: nil, host: .local, panes: panes, cells: [], workspaceMatches: false, bestPaneId: nil, focusedPanelId: focus)
        }
        XCTAssertEqual(group(focus: focused).previewPaneId, focused)
        XCTAssertEqual(group(focus: browser).previewPaneId, first)
        XCTAssertEqual(group(focus: nil).previewPaneId, first)
        let groups = [group(focus: focused)]
        XCTAssertNil(CommandPaletteSwitcherModel.previewPaneId(for: .pane(group: 0, pane: 0), in: groups))
        XCTAssertEqual(CommandPaletteSwitcherModel.previewPaneId(for: .pane(group: 0, pane: 1), in: groups), first)
        XCTAssertEqual(CommandPaletteSwitcherModel.previewPaneId(for: .workspace(group: 0), in: groups), focused)
    }

    func testVTParserReadsDefaultsAndRGBRuns() {
        let vt = "\u{1B}]10;rgb:dd/ee/ff\u{1B}\\\u{1B}]11;rgb:10/20/30\u{1B}\\" +
            "\u{1B}[0m\u{1B}[38;2;255;0;0mred\u{1B}[0m ok\r\n" +
            "\u{1B}[0m\u{1B}[48;2;0;0;255m\u{1B}[4X\u{1B}[4C\u{1B}[0mx"
        let screen = CommandPaletteVTScreenParser.parse(vt, columns: 10, rows: 5)
        XCTAssertEqual(screen.foreground, CommandPaletteRGB(red: 0xDD, green: 0xEE, blue: 0xFF))
        XCTAssertEqual(screen.background, CommandPaletteRGB(red: 0x10, green: 0x20, blue: 0x30))
        XCTAssertEqual(screen.lines.map(\.text), ["red ok", "    x"])
        XCTAssertEqual(screen.lines[0].runs, [
            CommandPaletteScreenRun(start: 0, length: 3, foreground: CommandPaletteRGB(red: 255, green: 0, blue: 0), background: nil, hasInk: true),
            CommandPaletteScreenRun(start: 4, length: 2, foreground: nil, background: nil, hasInk: true),
        ])
        XCTAssertEqual(screen.lines[1].runs, [
            CommandPaletteScreenRun(start: 0, length: 4, foreground: nil, background: CommandPaletteRGB(red: 0, green: 0, blue: 255), hasInk: false),
            CommandPaletteScreenRun(start: 4, length: 1, foreground: nil, background: nil, hasInk: true),
        ])
    }

    func testVTParserInverseWideCharsAndPalette() {
        let vt = "\u{1B}]10;rgb:ff/ff/ff\u{1B}\\\u{1B}]11;rgb:00/00/00\u{1B}\\\u{1B}[7m가\u{1B}[0m\u{1B}[31mz"
        let screen = CommandPaletteVTScreenParser.parse(vt, columns: 10, rows: 3)
        XCTAssertEqual(screen.lines[0].runs, [
            CommandPaletteScreenRun(start: 0, length: 2, foreground: CommandPaletteRGB(red: 0, green: 0, blue: 0), background: CommandPaletteRGB(red: 255, green: 255, blue: 255), hasInk: true),
            CommandPaletteScreenRun(start: 2, length: 1, foreground: CommandPaletteVTScreenParser.paletteColor(1), background: nil, hasInk: true),
        ])
        XCTAssertEqual(CommandPaletteVTScreenParser.paletteColor(16), CommandPaletteRGB(red: 0, green: 0, blue: 0))
        XCTAssertEqual(CommandPaletteVTScreenParser.paletteColor(231), CommandPaletteRGB(red: 255, green: 255, blue: 255))
    }

    func testVTParserClipsToColumnsAndKeepsLastRows() {
        let vt = (1...6).map { "line\($0)abcdef" }.joined(separator: "\r\n")
        let screen = CommandPaletteVTScreenParser.parse(vt, columns: 5, rows: 3)
        XCTAssertEqual(screen.lines.map(\.text), ["line4", "line5", "line6"])
    }

    func testVTParserDropsAWideCharacterThatDoesNotFitTheLastColumn() {
        let screen = CommandPaletteVTScreenParser.parse("ab\u{1B}[41m한글", columns: 3, rows: 1)
        XCTAssertEqual(screen.lines.map(\.text), ["ab"])
        for run in screen.lines.flatMap(\.runs) {
            XCTAssertLessThanOrEqual(run.start + run.length, 3)
        }
    }

    func testSwitcherKeyMapsOptionReturnToBringHere() {
        XCTAssertEqual(CommandPaletteSwitcherKeyRequest.key(keyCode: 36, flags: [.option]), .bringHere)
        XCTAssertEqual(CommandPaletteSwitcherKeyRequest.key(keyCode: 76, flags: [.option]), .bringHere)
        XCTAssertEqual(CommandPaletteSwitcherKeyRequest.key(keyCode: 36, flags: [.option, .capsLock]), .bringHere)
        XCTAssertEqual(CommandPaletteSwitcherKeyRequest.key(keyCode: 36, flags: [.option, .numericPad]), .bringHere)
        XCTAssertNil(CommandPaletteSwitcherKeyRequest.key(keyCode: 36, flags: []))
        XCTAssertNil(CommandPaletteSwitcherKeyRequest.key(keyCode: 36, flags: [.command]))
        XCTAssertNil(CommandPaletteSwitcherKeyRequest.key(keyCode: 36, flags: [.option, .shift]))
    }

    func testSwitcherKeyKeepsPlainArrowsAndDelete() {
        XCTAssertEqual(CommandPaletteSwitcherKeyRequest.key(keyCode: 123, flags: []), .left)
        XCTAssertEqual(CommandPaletteSwitcherKeyRequest.key(keyCode: 124, flags: [.numericPad, .function]), .right)
        XCTAssertEqual(CommandPaletteSwitcherKeyRequest.key(keyCode: 51, flags: []), .deleteBackward)
        XCTAssertNil(CommandPaletteSwitcherKeyRequest.key(keyCode: 123, flags: [.option]))
    }

    func testSurfaceTargetParsesSurfaceCommandIds() {
        let workspaceId = UUID()
        let panelId = UUID()
        let lower = "switcher.surface.\(workspaceId.uuidString.lowercased()).\(panelId.uuidString.lowercased())"
        let upper = "switcher.surface.\(workspaceId.uuidString.uppercased()).\(panelId.uuidString.uppercased())"
        for id in [lower, upper] {
            let target = CommandPaletteSwitcherModel.surfaceTarget(commandId: id)
            XCTAssertEqual(target?.workspaceId, workspaceId)
            XCTAssertEqual(target?.panelId, panelId)
        }
    }

    func testSurfaceTargetRejectsOtherCommandIds() {
        let w = UUID().uuidString, p = UUID().uuidString
        XCTAssertNil(CommandPaletteSwitcherModel.surfaceTarget(commandId: "switcher.workspace.\(w)"))
        XCTAssertNil(CommandPaletteSwitcherModel.surfaceTarget(commandId: "switcher.surface.nope.\(p)"))
        XCTAssertNil(CommandPaletteSwitcherModel.surfaceTarget(commandId: "switcher.surface.\(w)"))
        XCTAssertNil(CommandPaletteSwitcherModel.surfaceTarget(commandId: "switcher.surface.\(w).\(p).extra"))
    }

    // MARK: Panes on connected hosts

    private func remoteSource(hostID: String = "ssh:root@jwserver69:/run/tm.sock") -> CommandPaletteRemoteWorkspaceSource {
        CommandPaletteRemoteWorkspaceSource(
            hostID: hostID,
            host: server,
            workspaceID: Data([0x01, 0xab, 0x00]),
            title: "deploy",
            panes: [
                CommandPaletteRemotePaneSource(surfaceID: Data([0x10, 0x20]), title: "htop", directory: "/srv/app"),
                CommandPaletteRemotePaneSource(surfaceID: Data([0x30]), title: "logs", directory: nil),
            ]
        )
    }

    func testRemoteCommandIdsRoundTripHostIdsWithDots() {
        let hostID = "ssh:root@jw.server.69:/tmp/term-mesh.peer.sock"
        let workspaceID = Data([0x00, 0xff, 0x7f])
        let surfaceID = Data((0..<16).map { UInt8($0) })

        let paneId = CommandPaletteSwitcherModel.remoteSurfaceCommandId(hostID: hostID, workspaceID: workspaceID, surfaceID: surfaceID)
        let pane = CommandPaletteSwitcherModel.remoteSurfaceTarget(commandId: paneId)
        XCTAssertEqual(pane?.hostID, hostID)
        XCTAssertEqual(pane?.workspaceID, workspaceID)
        XCTAssertEqual(pane?.surfaceID, surfaceID)

        let workspaceCommandId = CommandPaletteSwitcherModel.remoteWorkspaceCommandId(hostID: hostID, workspaceID: workspaceID)
        let workspace = CommandPaletteSwitcherModel.remoteWorkspaceTarget(commandId: workspaceCommandId)
        XCTAssertEqual(workspace?.hostID, hostID)
        XCTAssertEqual(workspace?.workspaceID, workspaceID)

        // Neither parser accepts the other's id, and the local parser takes neither.
        XCTAssertNil(CommandPaletteSwitcherModel.remoteSurfaceTarget(commandId: workspaceCommandId))
        XCTAssertNil(CommandPaletteSwitcherModel.remoteWorkspaceTarget(commandId: paneId))
        XCTAssertNil(CommandPaletteSwitcherModel.surfaceTarget(commandId: paneId))
    }

    func testRemoteSurfaceTargetRejectsMalformedIds() {
        let prefix = CommandPaletteSwitcherModel.remoteSurfacePrefix
        for id in [prefix + "aa.bb", prefix + "aa.bb.cc.dd", prefix + "aa..cc", prefix + "a.bb.cc", prefix + "zz.bb.cc",
                   "switcher.surface.aa.bb.cc"] {
            XCTAssertNil(CommandPaletteSwitcherModel.remoteSurfaceTarget(commandId: id), id)
        }
    }

    func testRemoteSyntheticIdsAreStableAndDistinct() {
        let a = CommandPaletteSwitcherModel.remoteSyntheticID([Data("h".utf8), Data([1]), Data([2])])
        XCTAssertEqual(a, CommandPaletteSwitcherModel.remoteSyntheticID([Data("h".utf8), Data([1]), Data([2])]))
        // Moving a byte across a part boundary must not collide.
        XCTAssertNotEqual(a, CommandPaletteSwitcherModel.remoteSyntheticID([Data("h".utf8), Data([1, 2])]))
        XCTAssertNotEqual(a, CommandPaletteSwitcherModel.remoteSyntheticID([Data("h".utf8), Data([1]), Data([3])]))
        XCTAssertNotEqual(a, CommandPaletteSwitcherModel.remoteSyntheticID([Data("g".utf8), Data([1]), Data([2])]))
    }

    func testRemoteWorkspaceInputsCarryHostAndPaneCommands() {
        let source = remoteSource()
        let inputs = CommandPaletteSwitcherModel.remoteWorkspaceInputs([source])
        XCTAssertEqual(inputs.count, 1)
        let input = inputs[0]
        XCTAssertEqual(input.name, "deploy")
        XCTAssertEqual(input.mirrorHost, server)
        XCTAssertFalse(input.isCurrent)
        XCTAssertEqual(input.panes.map(\.title), ["htop", "logs"])
        XCTAssertEqual(input.panes.map(\.host), [server, server])
        XCTAssertEqual(Set(input.panes.map(\.panelId)).count, 2)
        XCTAssertEqual(
            CommandPaletteSwitcherModel.remoteSurfaceTarget(commandId: input.panes[0].commandId)?.surfaceID,
            Data([0x10, 0x20])
        )
        XCTAssertEqual(
            CommandPaletteSwitcherModel.remoteWorkspaceTarget(commandId: input.commandId)?.workspaceID,
            source.workspaceID
        )
        // Rebuilt from the same roster, the ids stay put, so a palette
        // refresh keeps the selection on the same row.
        let again = CommandPaletteSwitcherModel.remoteWorkspaceInputs([source])[0]
        XCTAssertEqual(again.workspaceId, input.workspaceId)
        XCTAssertEqual(again.panes.map(\.panelId), input.panes.map(\.panelId))
    }

    func testRemoteWorkspaceGroupsUnderItsHostAndMatchesPaneSearch() {
        let inputs = CommandPaletteSwitcherModel.remoteWorkspaceInputs([remoteSource()])
        XCTAssertEqual(CommandPaletteSwitcherModel.hosts(in: inputs).map(\.key), [server.key])

        let paneCommandId = inputs[0].panes[1].commandId
        let groups = CommandPaletteSwitcherModel.groups(
            workspaces: inputs,
            rankedCommandIds: [paneCommandId],
            queryIsEmpty: false,
            homeDirectory: "/Users/me"
        )
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].host, server)
        XCTAssertEqual(groups[0].bestPaneId, inputs[0].panes[1].panelId)
        XCTAssertEqual(groups[0].panes.filter(\.isMatch).map(\.commandId), [paneCommandId])
    }

    // MARK: - Option+Return footer action

    private func bringHere(
        _ source: CommandPaletteBringHereSource?,
        destinationIsMirror: Bool? = false
    ) -> CommandPaletteBringHereAction? {
        CommandPaletteSwitcherModel.bringHereAction(source: source, destinationIsMirror: destinationIsMirror)
    }

    func testBringHereMovesALocalPaneFromAnotherWorkspace() {
        XCTAssertEqual(
            bringHere(.workspacePane(isInDestination: false, isRelayViewer: false, sourceIsMirror: false)),
            .moveHere
        )
    }

    func testBringHereOpensAnotherViewOfARelayPane() {
        XCTAssertEqual(
            bringHere(.workspacePane(isInDestination: false, isRelayViewer: true, sourceIsMirror: false)),
            .openHereToo
        )
        // A relay pane inside a mirror is a viewer too, so it still opens here.
        XCTAssertEqual(
            bringHere(.workspacePane(isInDestination: false, isRelayViewer: true, sourceIsMirror: true)),
            .openHereToo
        )
    }

    func testBringHereHidesForANonRelayPaneInsideAMirror() {
        XCTAssertNil(bringHere(.workspacePane(isInDestination: false, isRelayViewer: false, sourceIsMirror: true)))
    }

    func testBringHereHidesForAPaneAlreadyInTheCurrentWorkspace() {
        XCTAssertNil(bringHere(.workspacePane(isInDestination: true, isRelayViewer: false, sourceIsMirror: false)))
        XCTAssertNil(bringHere(.workspacePane(isInDestination: true, isRelayViewer: true, sourceIsMirror: false)))
    }

    func testBringHereOpensAListedHostPaneAndHidesAnUnlistedOne() {
        XCTAssertEqual(bringHere(.hostPane(listed: true)), .openHereToo)
        XCTAssertNil(bringHere(.hostPane(listed: false)))
    }

    func testBringHereHidesWhenTheCurrentWorkspaceIsAMirrorOrMissing() {
        let local = CommandPaletteBringHereSource.workspacePane(
            isInDestination: false, isRelayViewer: false, sourceIsMirror: false
        )
        XCTAssertNil(bringHere(local, destinationIsMirror: true))
        XCTAssertNil(bringHere(.hostPane(listed: true), destinationIsMirror: true))
        XCTAssertNil(bringHere(local, destinationIsMirror: nil))
    }

    func testBringHereHidesForRowsWithoutAPane() {
        XCTAssertNil(bringHere(nil))
    }

    func testBringHereFooterLabelsNameTheAction() {
        XCTAssertEqual(CommandPaletteBringHereAction.moveHere.footerLabel, "Move here")
        XCTAssertEqual(CommandPaletteBringHereAction.openHereToo.footerLabel, "Open here too")
    }

    // MARK: - Footer translations

    /// Every footer key, including the `%lld` keys SwiftUI builds from
    /// `Text("\(count) …")`, resolves to Korean from the compiled catalog.
    func testFooterLabelsHaveKoreanTranslations() {
        let suite = "palette-footer-ko.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(AppLanguage.korean.rawValue, forKey: LanguageSettings.languageModeKey)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        let expected: [String: String] = [
            "Move": "이동", "Run": "실행", "Open": "열기", "Close": "닫기",
            "Workspace": "워크스페이스", "Pane": "pane", "Switch": "전환", "Fold": "접기",
            "All hosts": "모든 호스트", "Move here": "여기로 옮기기", "Open here too": "여기에도 열기",
            "%lld result": "결과 %lld개", "%lld results": "결과 %lld개",
            "%lld workspace": "워크스페이스 %lld개", "%lld workspaces": "워크스페이스 %lld개",
            "%lld pane": "pane %lld개", "%lld panes": "pane %lld개",
            "Not running": "실행 중 아님", "Can't receive messages": "메시지를 받을 수 없음",
            "Agents without a pane": "pane 없는 에이전트", "No pane here": "이 Mac에 pane 없음", "Agent": "에이전트",
            "This agent has no pane on this Mac, so there is nothing to show or focus.":
                "이 에이전트는 이 Mac에 pane이 없어 보여 주거나 포커스할 내용이 없습니다.",
        ]
        for (key, korean) in expected {
            XCTAssertEqual(LanguageSettings.localized(key, defaults: defaults), korean, key)
        }
    }

    // MARK: - Agents across hosts

    func testRecipientRowParsesTheTeamRecipientsShape() throws {
        let leader = try XCTUnwrap(CommandPaletteAgentRecipient(row: [
            "team_name": "t", "agent_id": "L", "agent_name": "leader", "role": "leader",
            "provider": "claude", "can_receive": true, "unavailable_reason": NSNull(),
            "host": "this-mac", "host_key": NSNull(),
        ]))
        XCTAssertEqual(leader, CommandPaletteAgentRecipient(
            teamName: "t", agentID: "L", name: "leader", provider: "claude", isLeader: true, unavailableReason: nil
        ))

        let remote = try XCTUnwrap(CommandPaletteAgentRecipient(row: [
            "team_name": "t", "agent_id": "m1", "agent_name": "executor", "role": "member",
            "provider": "codex", "can_receive": false, "unavailable_reason": "query_owning_host",
            "host": "mac-studio", "host_key": "ssh:studio",
        ]))
        XCTAssertFalse(remote.isLeader)
        XCTAssertEqual(remote.unavailableReason, "query_owning_host")

        // A row that says it cannot receive but names no reason is still unavailable.
        let noReason = try XCTUnwrap(CommandPaletteAgentRecipient(row: [
            "team_name": "t", "agent_id": "m2", "agent_name": "x", "can_receive": false,
        ]))
        XCTAssertEqual(noReason.unavailableReason, "unknown")
        XCTAssertEqual(noReason.provider, "unknown")

        XCTAssertNil(CommandPaletteAgentRecipient(row: ["team_name": "t", "agent_name": "x"]))
    }

    func testAgentReachNamesOnlyStatesThisMacKnows() {
        XCTAssertEqual(CommandPaletteSwitcherModel.agentReach(unavailableReason: nil), .canReceive)
        XCTAssertEqual(CommandPaletteSwitcherModel.agentReach(unavailableReason: "query_owning_host"), .decidedByHost)
        XCTAssertEqual(CommandPaletteSwitcherModel.agentReach(unavailableReason: "session_not_running"), .notRunning)
        for reason in ["no_managed_input_transport", "unsupported_provider", "worker_inbox_requires_team_authority",
                       "migration_in_flight", "inbox_registration_unavailable", "unknown"] {
            XCTAssertEqual(CommandPaletteSwitcherModel.agentReach(unavailableReason: reason), .cannotReceive, reason)
        }
        XCTAssertNil(CommandPaletteAgentReach.canReceive.label)
        XCTAssertNil(CommandPaletteAgentReach.decidedByHost.label)
        XCTAssertEqual(CommandPaletteAgentReach.notRunning.label, "Not running")
        XCTAssertEqual(CommandPaletteAgentReach.cannotReceive.label, "Can't receive messages")
    }

    func testAgentsJoinToTheirPanesAcrossHostsAndTeams() {
        let leaderPanel = UUID(), remotePanel = UUID(), otherTeamPanel = UUID()
        let recipients = [
            CommandPaletteAgentRecipient(teamName: "a", agentID: "m1", name: "executor", provider: "codex", isLeader: false, unavailableReason: "query_owning_host"),
            CommandPaletteAgentRecipient(teamName: "a", agentID: "headless", name: "explorer", provider: "claude", isLeader: false, unavailableReason: "no_managed_input_transport"),
            CommandPaletteAgentRecipient(teamName: "a", agentID: leaderPanel.uuidString, name: "leader", provider: "claude", isLeader: true, unavailableReason: nil),
            // Same agent id in another team is another agent.
            CommandPaletteAgentRecipient(teamName: "b", agentID: "m1", name: "reviewer", provider: "claude", isLeader: false, unavailableReason: "session_not_running"),
        ]
        let panels: [CommandPaletteAgentKey: UUID] = [
            CommandPaletteAgentKey(teamName: "a", agentID: "m1"): remotePanel,
            CommandPaletteAgentKey(teamName: "a", agentID: leaderPanel.uuidString): leaderPanel,
            CommandPaletteAgentKey(teamName: "b", agentID: "m1"): otherTeamPanel,
        ]
        let agents = CommandPaletteSwitcherModel.agentsByPanel(recipients: recipients, panels: panels)

        XCTAssertEqual(agents.count, 3, "an agent with no pane here gets no row")
        XCTAssertEqual(agents[remotePanel], CommandPaletteSwitcherAgent(name: "executor", provider: "codex", teamName: "a", isLeader: false, reach: .decidedByHost))
        XCTAssertEqual(agents[leaderPanel], CommandPaletteSwitcherAgent(name: "leader", provider: "claude", teamName: "a", isLeader: true, reach: .canReceive))
        XCTAssertEqual(agents[otherTeamPanel]?.name, "reviewer")
        XCTAssertEqual(agents[otherTeamPanel]?.reach, .notRunning)
    }

    func testFirstRecipientKeepsAPaneTwoRowsName() {
        let panel = UUID()
        let recipients = [
            CommandPaletteAgentRecipient(teamName: "a", agentID: "1", name: "first", provider: "claude", isLeader: false, unavailableReason: nil),
            CommandPaletteAgentRecipient(teamName: "b", agentID: "2", name: "second", provider: "codex", isLeader: false, unavailableReason: nil),
        ]
        let panels: [CommandPaletteAgentKey: UUID] = [
            CommandPaletteAgentKey(teamName: "a", agentID: "1"): panel,
            CommandPaletteAgentKey(teamName: "b", agentID: "2"): panel,
        ]
        XCTAssertEqual(CommandPaletteSwitcherModel.agentsByPanel(recipients: recipients, panels: panels)[panel]?.name, "first")
    }

    func testAgentKeywordsFindAPaneByNameCliAndTeam() {
        XCTAssertEqual(CommandPaletteSwitcherModel.agentKeywords(nil), [])
        let member = CommandPaletteSwitcherAgent(name: "executor", provider: "codex", teamName: "mesh", isLeader: false, reach: .canReceive)
        XCTAssertEqual(CommandPaletteSwitcherModel.agentKeywords(member), ["executor", "codex", "mesh", "agent"])
        let leader = CommandPaletteSwitcherAgent(name: "leader", provider: "claude", teamName: "mesh", isLeader: true, reach: .canReceive)
        XCTAssertTrue(CommandPaletteSwitcherModel.agentKeywords(leader).contains("leader"))
    }

    func testGroupsCarryTheAgentOfARemotePane() {
        let agent = CommandPaletteSwitcherAgent(name: "executor", provider: "codex", teamName: "mesh", isLeader: false, reach: .decidedByHost)
        var remote = pane(title: "Codex", host: studio)
        remote.agent = agent
        let plain = pane()
        let groups = CommandPaletteSwitcherModel.groups(
            workspaces: [workspace("w", panes: [plain, remote])],
            rankedCommandIds: [remote.commandId],
            queryIsEmpty: false,
            homeDirectory: ""
        )
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].panes.map(\.agent), [nil, agent])
        XCTAssertEqual(groups[0].bestPaneId, remote.panelId)
        XCTAssertEqual(groups[0].panes[1].host, studio)
    }

    func testLeaderIdsFromAnAppAndADaemonNameTheSameAgent() {
        let surface = UUID()
        let hex = withUnsafeBytes(of: surface.uuid) { Data($0) }.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(CommandPaletteSwitcherModel.normalizedAgentID(surface.uuidString), hex)
        XCTAssertEqual(CommandPaletteSwitcherModel.normalizedAgentID(hex.uppercased()), hex)
        XCTAssertEqual(
            CommandPaletteAgentKey(hostKey: "h", teamName: "t", agentID: surface.uuidString),
            CommandPaletteAgentKey(hostKey: "h", teamName: "t", agentID: hex)
        )
    }

    func testRemoteAgentsJoinTheirHostSurfaceOrAreListedWithoutAPane() {
        let leaderSurface = UUID()
        let leaderBytes = withUnsafeBytes(of: leaderSurface.uuid) { Data($0) }
        let memberSurface = Data(repeating: 7, count: 16)
        let relayPanel = UUID()
        let roster = [
            CommandPaletteRosterAgent(hostKey: "studio", teamName: "t", agentID: leaderBytes.map { String(format: "%02x", $0) }.joined(), name: "leader", provider: "claude", isLeader: true, surfaceID: leaderBytes),
            CommandPaletteRosterAgent(hostKey: "studio", teamName: "t", agentID: "m1", name: "executor", provider: "codex", isLeader: false, surfaceID: memberSurface),
            CommandPaletteRosterAgent(hostKey: "studio", teamName: "t", agentID: "m2", name: "explorer", provider: "claude", isLeader: false, surfaceID: nil),
        ]
        // An app host names its leader by panel UUID; the roster by surface bytes.
        let answer = [
            CommandPaletteAgentRecipient(teamName: "t", agentID: leaderSurface.uuidString, name: "leader", provider: "claude", isLeader: true, unavailableReason: nil, hostKey: "studio"),
            CommandPaletteAgentRecipient(teamName: "t", agentID: "m1", name: "executor", provider: "codex", isLeader: false, unavailableReason: "session_not_running", hostKey: "studio"),
            CommandPaletteAgentRecipient(teamName: "t", agentID: "m2", name: "explorer", provider: "claude", isLeader: false, unavailableReason: "no_managed_input_transport", hostKey: "studio"),
        ]
        // A local team with the same name stays its own team.
        let localPanel = UUID()
        let local = CommandPaletteLocalAgents(
            recipients: [CommandPaletteAgentRecipient(teamName: "t", agentID: "m1", name: "local", provider: "codex", isLeader: false, unavailableReason: nil)],
            panels: [CommandPaletteAgentKey(teamName: "t", agentID: "m1"): localPanel]
        )
        let placement = CommandPaletteSwitcherModel.placeAgents(
            local: local,
            roster: roster,
            remoteRecipients: ["studio": ["t": answer]],
            surfacePanels: [
                CommandPaletteSurfaceKey(hostKey: "studio", surfaceID: leaderBytes): relayPanel,
                // The same surface id on another host is another surface.
                CommandPaletteSurfaceKey(hostKey: "mini", surfaceID: memberSurface): UUID(),
            ],
            hosts: ["studio": studio]
        )

        XCTAssertEqual(placement.byPanel[localPanel]?.name, "local")
        XCTAssertEqual(placement.byPanel[relayPanel], CommandPaletteSwitcherAgent(name: "leader", provider: "claude", teamName: "t", isLeader: true, reach: .canReceive))
        XCTAssertEqual(placement.byPanel.count, 2)
        XCTAssertEqual(placement.paneless.map(\.agent.name), ["executor", "explorer"])
        XCTAssertEqual(placement.paneless.map(\.agent.reach), [.notRunning, .cannotReceive])
        XCTAssertEqual(placement.paneless.map(\.host), [studio, studio])
    }

    func testAHostAnsweringUnderItsOwnTeamNameJoinsTheTeamThatWasAsked() {
        let surface = Data(repeating: 3, count: 16)
        let relayPanel = UUID()
        let roster = [
            CommandPaletteRosterAgent(hostKey: "studio", teamName: "Project A", agentID: "m1", name: "executor", provider: "codex", isLeader: false, surfaceID: surface),
        ]
        // Asked by Project id, the daemon names the team by that id.
        let answer = [
            CommandPaletteAgentRecipient(teamName: "proj-a", agentID: "m1", name: "executor", provider: "codex", isLeader: false, unavailableReason: "no_managed_input_transport", hostKey: "studio"),
        ]
        let placement = CommandPaletteSwitcherModel.placeAgents(
            local: CommandPaletteLocalAgents(),
            roster: roster,
            remoteRecipients: ["studio": ["Project A": answer]],
            surfacePanels: [CommandPaletteSurfaceKey(hostKey: "studio", surfaceID: surface): relayPanel],
            hosts: ["studio": studio]
        )

        XCTAssertEqual(placement.byPanel[relayPanel], CommandPaletteSwitcherAgent(name: "executor", provider: "codex", teamName: "Project A", isLeader: false, reach: .cannotReceive))
        XCTAssertTrue(placement.paneless.isEmpty)
    }

    func testATeamItsHostHasNotAnsweredForShowsItsRoster() {
        let roster = [
            CommandPaletteRosterAgent(hostKey: "studio", teamName: "t", agentID: "m1", name: "executor", provider: "codex", isLeader: false, surfaceID: nil),
        ]
        let placement = CommandPaletteSwitcherModel.placeAgents(
            local: CommandPaletteLocalAgents(),
            roster: roster,
            remoteRecipients: ["studio": ["other": []]],
            hosts: ["studio": studio]
        )
        XCTAssertEqual(placement.paneless.map(\.agent), [
            CommandPaletteSwitcherAgent(name: "executor", provider: "codex", teamName: "t", isLeader: false, reach: .decidedByHost),
        ])
    }

    func testPanelessAgentsFormAGroupPerHostWithNothingToPreview() {
        let agent = CommandPaletteSwitcherAgent(name: "explorer", provider: "claude", teamName: "t", isLeader: false, reach: .cannotReceive)
        let inputs = CommandPaletteSwitcherModel.panelessAgentInputs([
            CommandPalettePanelessAgent(host: studio, key: CommandPaletteAgentKey(hostKey: studio.key, teamName: "t", agentID: "m2"), agent: agent),
            CommandPalettePanelessAgent(host: .local, key: CommandPaletteAgentKey(teamName: "t", agentID: "m3"), agent: agent),
        ], groupName: "Agents without a pane")
        XCTAssertEqual(inputs.map { CommandPaletteSwitcherModel.workspaceHost(of: $0) }, [studio, .local])
        XCTAssertEqual(inputs[0].panes.first?.commandId, CommandPaletteSwitcherModel.agentCommandId(CommandPaletteAgentKey(hostKey: studio.key, teamName: "t", agentID: "m2")))

        let groups = CommandPaletteSwitcherModel.groups(workspaces: inputs, rankedCommandIds: [], queryIsEmpty: true, homeDirectory: "")
        XCTAssertTrue(groups.allSatisfy(\.isAgentDirectory))
        XCTAssertNil(groups[0].previewPaneId)
        XCTAssertNil(CommandPaletteSwitcherModel.previewPaneId(for: .pane(group: 0, pane: 0), in: groups))

        let rows = CommandPaletteSwitcherModel.rows(
            groups: groups,
            hosts: CommandPaletteSwitcherModel.hosts(in: inputs),
            options: CommandPaletteSwitcherRowOptions(
                style: .preview, grouping: .workspace, hostScope: nil, queryIsEmpty: true,
                expandedWorkspaces: [:], collapsedHosts: [], hostsMatchingQuery: []
            )
        )
        XCTAssertFalse(rows.contains { if case .wholeWorkspace = $0.kind { return true } else { return false } },
                       "a group of agents is not a workspace to open")
    }

    @MainActor
    func testAgentDirectoryAsksAHostAgainOnlyWhenItsTeamsChange() async {
        var asked: [CommandPaletteAgentHostSnapshot] = []
        let row = CommandPaletteAgentRecipient(teamName: "t", agentID: "m1", name: "executor", provider: "codex", isLeader: false, unavailableReason: nil, hostKey: "studio")
        let directory = CommandPaletteAgentDirectory(readLocal: { CommandPaletteLocalAgents() }, fetchRemote: { snapshot in
            asked.append(snapshot)
            return ["t": [row]]
        })
        let first = CommandPaletteAgentHostSnapshot(teamHost: .direct(sockPath: "/s"), paletteHostKey: "studio", teams: [.init(name: "t", projectID: "")], signature: ["t/m1"])
        directory.update(hosts: [first])
        directory.update(hosts: [first])
        await waitUntil { directory.remoteRecipients["studio"] != nil }
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(directory.remoteRecipients["studio"]?["t"], [row])

        directory.update(hosts: [CommandPaletteAgentHostSnapshot(teamHost: .direct(sockPath: "/s"), paletteHostKey: "studio", teams: [.init(name: "t", projectID: "")], signature: ["t/m1/m2"])])
        await waitUntil { asked.count == 2 && directory.remoteRecipients["studio"] != nil }
        XCTAssertEqual(asked.count, 2)

        directory.update(hosts: [])
        XCTAssertNil(directory.remoteRecipients["studio"], "a disconnected host's agents go away")
    }

    @MainActor
    func testAgentDirectoryDropsAnAnswerForAHostThatChangedMeanwhile() async {
        var release: CheckedContinuation<Void, Never>?
        let directory = CommandPaletteAgentDirectory(readLocal: { CommandPaletteLocalAgents() }, fetchRemote: { snapshot in
            if snapshot.teamHost == .direct(sockPath: "/old") {
                await withCheckedContinuation { release = $0 }
            }
            return ["t": [CommandPaletteAgentRecipient(teamName: "t", agentID: snapshot.teamHost == .direct(sockPath: "/old") ? "/old" : "/new", name: "n", provider: "p", isLeader: false, unavailableReason: nil, hostKey: "studio")]]
        })
        directory.update(hosts: [CommandPaletteAgentHostSnapshot(teamHost: .direct(sockPath: "/old"), paletteHostKey: "studio", teams: [.init(name: "t", projectID: "")], signature: ["t"])])
        await waitUntil { release != nil }
        directory.update(hosts: [CommandPaletteAgentHostSnapshot(teamHost: .direct(sockPath: "/new"), paletteHostKey: "studio", teams: [.init(name: "t", projectID: "")], signature: ["t"])])
        await waitUntil { directory.remoteRecipients["studio"] != nil }
        release?.resume()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(directory.remoteRecipients["studio"]?["t"]?.map(\.agentID), ["/new"])
    }

    @MainActor
    func testAgentDirectoryCancelsALookupForAHostThatDisconnects() async {
        var release: CheckedContinuation<Void, Never>?
        var sawCancel = false
        var finished = false
        let directory = CommandPaletteAgentDirectory(readLocal: { CommandPaletteLocalAgents() }, fetchRemote: { _ in
            await withCheckedContinuation { release = $0 }
            sawCancel = Task.isCancelled
            finished = true
            return ["t": [CommandPaletteAgentRecipient(teamName: "t", agentID: "m1", name: "n", provider: "p", isLeader: false, unavailableReason: nil, hostKey: "studio")]]
        })
        directory.update(hosts: [CommandPaletteAgentHostSnapshot(teamHost: .direct(sockPath: "/s"), paletteHostKey: "studio", teams: [.init(name: "t", projectID: "")], signature: ["t"])])
        await waitUntil { release != nil }
        let before = directory.revision
        directory.update(hosts: [])
        release?.resume()
        await waitUntil { finished }
        for _ in 0..<20 { await Task.yield() }

        XCTAssertTrue(sawCancel, "the lookup of a disconnected host is cancelled")
        XCTAssertNil(directory.remoteRecipients["studio"], "its late answer is not cached")
        XCTAssertEqual(directory.revision, before)
    }

    @MainActor
    func testAgentDirectoryCancelsALookupWhenTheSameHostMovesOrItsTeamsChange() async {
        let studio = { (sock: String, signature: [String]) in
            CommandPaletteAgentHostSnapshot(teamHost: .direct(sockPath: sock), paletteHostKey: "studio", teams: [.init(name: "t", projectID: "")], signature: signature)
        }
        for next in [studio("/moved", ["t"]), studio("/s", ["t", "t/m2"])] {
            var release: CheckedContinuation<Void, Never>?
            var cancelled: [String: Bool] = [:]
            let directory = CommandPaletteAgentDirectory(readLocal: { CommandPaletteLocalAgents() }, fetchRemote: { snapshot in
                let label = "\(snapshot.teamHost) \(snapshot.signature)"
                if snapshot == studio("/s", ["t"]) {
                    await withCheckedContinuation { release = $0 }
                }
                cancelled[label] = Task.isCancelled
                return ["t": [CommandPaletteAgentRecipient(teamName: "t", agentID: label, name: "n", provider: "p", isLeader: false, unavailableReason: nil, hostKey: "studio")]]
            })
            directory.update(hosts: [studio("/s", ["t"])])
            await waitUntil { release != nil }
            directory.update(hosts: [next])
            await waitUntil { directory.remoteRecipients["studio"] != nil }
            release?.resume()
            await waitUntil { cancelled.count == 2 }
            for _ in 0..<20 { await Task.yield() }

            let first = "\(studio("/s", ["t"]).teamHost) \(["t"])"
            XCTAssertEqual(cancelled[first], true, "the lookup for the old snapshot is cancelled when it becomes \(next)")
            XCTAssertEqual(directory.remoteRecipients["studio"]?["t"]?.map(\.agentID), ["\(next.teamHost) \(next.signature)"])
        }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() {
            await Task.yield()
        }
    }

}
