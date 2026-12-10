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
        ]
        for (key, korean) in expected {
            XCTAssertEqual(LanguageSettings.localized(key, defaults: defaults), korean, key)
        }
    }
}
