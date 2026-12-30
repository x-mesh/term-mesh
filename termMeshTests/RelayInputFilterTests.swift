import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// The Rust tests of `TerminalResponseFilter` in
/// `daemon/term-mesh-peer-relay/src/main.rs`, with the same inputs and
/// expectations. A manual-IO relay pane must filter exactly as the helper does.
final class RelayInputFilterTests: XCTestCase {
    private func b(_ s: String) -> [UInt8] { Array(s.utf8) }

    private func filter(_ s: String) -> [UInt8] {
        var f = RelayInputFilter()
        return f.process(b(s))
    }

    func testDropsTextAreaSizeReport() {
        XCTAssertEqual(filter("\u{1B}[8;46;120t"), [])
    }

    func testDropsWindowPositionAndPixelSizeReports() {
        var f = RelayInputFilter()
        XCTAssertEqual(f.process(b("\u{1B}[3;0;25t")), [])
        XCTAssertEqual(f.process(b("\u{1B}[4;1080;1920t")), [])
    }

    func testKeepsAWindowOpCommandThatCarriesNoParameters() {
        var f = RelayInputFilter()
        XCTAssertEqual(f.process(b("\u{1B}[22t")), b("\u{1B}[22t"))
        XCTAssertEqual(f.process(b("\u{1B}[23t")), b("\u{1B}[23t"))
    }

    func testDropsTheTitleReportThatCarriedAnotherPanesStatusLine() {
        XCTAssertEqual(filter("\u{1B}]lthinking with xhigh effort\u{1B}\\"), [])
    }

    func testDropsTheIconLabelReport() {
        XCTAssertEqual(filter("\u{1B}]Lsome icon\u{07}"), [])
    }

    func testKeepsATitleTheUserSets() {
        var f = RelayInputFilter()
        XCTAssertEqual(f.process(b("\u{1B}]0;my title\u{07}")), b("\u{1B}]0;my title\u{07}"))
        XCTAssertEqual(f.process(b("\u{1B}]2;my title\u{07}")), b("\u{1B}]2;my title\u{07}"))
    }

    func testPassesPlainUserInput() {
        XCTAssertEqual(filter("gk pull\r"), b("gk pull\r"))
    }

    func testPassesArrowKeyInput() {
        XCTAssertEqual(filter("\u{1B}[A"), b("\u{1B}[A"))
    }

    func testPassesKittyArrowPressAndRepeatEvents() {
        XCTAssertEqual(filter("\u{1B}[1;1:1B"), b("\u{1B}[1;1:1B"))
        XCTAssertEqual(filter("\u{1B}[1;1:2A"), b("\u{1B}[1;1:2A"))
    }

    func testDropsKittyArrowReleaseEvents() {
        XCTAssertEqual(filter("\u{1B}[1;1:3A"), [])
        XCTAssertEqual(filter("\u{1B}[1;1:3B"), [])
        XCTAssertEqual(filter("\u{1B}[1;2:3A"), [])
        XCTAssertEqual(filter("\u{1B}[1;5:3P"), [])
    }

    func testDropsKittyTildeSpecialReleaseEvents() {
        XCTAssertEqual(filter("\u{1B}[5;1:3~"), [])
        XCTAssertEqual(filter("\u{1B}[13;2:3~"), [])
    }

    func testTranslatesASCIICSIUCtrlCToETX() {
        XCTAssertEqual(filter("\u{1B}[99;5u"), [0x03])
    }

    func testTranslatesCSIUEscapeToEscape() {
        XCTAssertEqual(filter("\u{1B}[27u"), [0x1B])
        XCTAssertEqual(filter("\u{1B}[27;1u"), [0x1B])
        XCTAssertEqual(filter("\u{1B}[27;1:1u"), [0x1B])
        XCTAssertEqual(filter("\u{1B}[27;1:2u"), [0x1B])
    }

    func testTranslatesShiftEnterToNewline() {
        XCTAssertEqual(filter("\u{1B}[13;2u"), [0x0A])
        XCTAssertEqual(filter("\u{1B}[13;2:1u"), [0x0A])
        XCTAssertEqual(filter("\u{1B}[13;2:2u"), [0x0A])
        XCTAssertEqual(filter("\u{1B}[27;2;13~"), [0x0A])
    }

    func testTranslatesModifyOtherKeysShiftEnterSplitAcrossReads() {
        var f = RelayInputFilter()
        XCTAssertEqual(f.process(b("\u{1B}[27;2;")), [])
        XCTAssertEqual(f.process(b("13~")), [0x0A])
    }

    func testPassesOtherModifyOtherKeysSequencesUnchanged() {
        XCTAssertEqual(filter("\u{1B}[27;5;99~"), b("\u{1B}[27;5;99~"))
        XCTAssertEqual(filter("\u{1B}[27;2;9~"), b("\u{1B}[27;2;9~"))
    }

    func testDropsShiftEnterReleaseEvent() {
        XCTAssertEqual(filter("\u{1B}[13;2:3u"), [])
    }

    func testDropsCSIUEscapeReleaseEvent() {
        XCTAssertEqual(filter("\u{1B}[27;1:3u"), [])
    }

    func testDropsCSIUPrintableReleaseEvent() {
        XCTAssertEqual(filter("\u{1B}[97;1:3u"), [])
        XCTAssertEqual(filter("\u{1B}[106:74;2:3u"), [])
        XCTAssertEqual(filter("\u{1B}[127;1:3;65u"), [])
        XCTAssertEqual(filter("\u{1B}[337::91;5:3u"), [])
    }

    func testDropsCSIUModifierReleaseEvent() {
        XCTAssertEqual(filter("\u{1B}[57442;5:3u"), [])
    }

    func testTranslatesCSIUBasicControlKeys() {
        XCTAssertEqual(filter("\u{1B}[9u"), [0x09])
        XCTAssertEqual(filter("\u{1B}[13u"), [0x0D])
        XCTAssertEqual(filter("\u{1B}[127u"), [0x7F])
    }

    func testTranslatesKoreanIMECSIUCtrlCToETX() {
        XCTAssertEqual(filter("\u{1B}[12618;5u"), [0x03])
    }

    func testTranslatesReportedKoreanIMECSIUCtrlA() {
        XCTAssertEqual(filter("\u{1B}[12609;5u"), [0x01])
    }

    func testHoldsLoneEscapePendingForFollowup() {
        var f = RelayInputFilter()
        XCTAssertEqual(f.process(b("\u{1B}")), [])
        XCTAssertTrue(f.hasPendingSequence)
        XCTAssertEqual(f.flushPendingSequence(), [0x1B])
        XCTAssertFalse(f.hasPendingSequence)
    }

    func testFlushPendingSequenceIsNoopWhenIdle() {
        var f = RelayInputFilter()
        XCTAssertEqual(f.flushPendingSequence(), [])
    }

    func testFlushesTruncatedCSIBeforeItCanAbsorbLaterKeys() {
        var f = RelayInputFilter()
        XCTAssertEqual(f.process(b("\u{1B}[13;")), [])
        XCTAssertTrue(f.hasPendingSequence)
        XCTAssertEqual(f.flushPendingSequence(), b("\u{1B}[13;"))
        XCTAssertEqual(f.process(b("\r")), b("\r"))
    }

    func testFlushesTruncatedOSCAndPreservesPossibleSTEscape() {
        var f = RelayInputFilter()
        XCTAssertEqual(f.process(b("\u{1B}]11;rgb:ffff\u{1B}")), [])
        XCTAssertTrue(f.hasPendingSequence)
        XCTAssertEqual(f.flushPendingSequence(), b("\u{1B}]11;rgb:ffff\u{1B}"))
        XCTAssertEqual(f.process(b("\r")), b("\r"))
    }

    func testDropsOSC11RGBResponseWithST() {
        XCTAssertEqual(filter("\u{1B}]11;rgb:f8f8/efef/e7e7\u{1B}\\"), [])
    }

    func testDropsOSC10RGBResponseWithBEL() {
        XCTAssertEqual(filter("\u{1B}]10;rgb:ffff/ffff/ffff\u{07}"), [])
    }

    func testKeepsNonColorOSCInput() {
        XCTAssertEqual(filter("\u{1B}]0;title\u{07}"), b("\u{1B}]0;title\u{07}"))
    }

    func testDropsCursorPositionReport() {
        XCTAssertEqual(filter("\u{1B}[2;1R"), [])
    }

    func testDropsStatusAndDeviceAttributeResponses() {
        XCTAssertEqual(filter("\u{1B}[0n"), [])
        XCTAssertEqual(filter("\u{1B}[?1;2c"), [])
        XCTAssertEqual(filter("\u{1B}[>1;95;0c"), [])
    }

    func testDropsFocusInOutEvents() {
        XCTAssertEqual(filter("\u{1B}[I"), [])
        XCTAssertEqual(filter("\u{1B}[O"), [])
    }

    func testDropsKittyKeyboardStateResponse() {
        XCTAssertEqual(filter("\u{1B}[?7u"), [])
        XCTAssertEqual(filter("\u{1B}[?31u"), [])
    }

    func testDropsMixedResponseBurstWithoutTouchingUserText() {
        XCTAssertEqual(filter("ok\u{1B}]11;rgb:f8f8/efef/e7e7\u{1B}\\\u{1B}[2;1R\r"), b("ok\r"))
    }

    func testHandlesSplitOSCResponse() {
        var f = RelayInputFilter()
        XCTAssertEqual(f.process(b("\u{1B}]11;rgb:f8")), [])
        XCTAssertEqual(f.process(b("f8/efef/e7e7\u{1B}\\")), [])
    }

    func testHandlesSplitCPRResponse() {
        var f = RelayInputFilter()
        XCTAssertEqual(f.process(b("\u{1B}[2;")), [])
        XCTAssertEqual(f.process(b("1R")), [])
    }

    func testDropsResponsesSplitAfterEscape() {
        for tail in ["[2;1R", "[?7u", "[27;1:3u", "[1;1:3B", "]11;rgb:f8f8/efef/e7e7\u{1B}\\", "]52;c;SGVsbG8=\u{07}"] {
            var f = RelayInputFilter()
            XCTAssertEqual(f.process(b("\u{1B}")), [], tail)
            XCTAssertEqual(f.process(b(tail)), [], tail)
        }
    }

    func testDropsOSC52ClipboardReadReply() {
        XCTAssertEqual(filter("\u{1B}]52;c;SGVsbG8gd29ybGQ=\u{07}"), [])
        XCTAssertEqual(filter("\u{1B}]52;c;SGVsbG8gd29ybGQ=\u{1B}\\"), [])
    }

    func testDropsOSC4PaletteResponse() {
        XCTAssertEqual(filter("\u{1B}]4;5;rgb:8080/8080/8080\u{07}"), [])
    }

    func testDropsOSC5522KittyExtensionResponse() {
        XCTAssertEqual(filter("\u{1B}]5522;c;ZGF0YQ==\u{07}"), [])
    }

    func testDropsOSC7501SupportResponse() {
        XCTAssertEqual(filter("\u{1B}]7501;?\u{07}"), [])
        XCTAssertEqual(filter("\u{1B}]7501;?:states=idle,working\u{1B}\\"), [])
        XCTAssertEqual(filter("\u{1B}]7501;state=idle\u{07}"), b("\u{1B}]7501;state=idle\u{07}"))
    }

    func testKeepsOSC0TitleSet() {
        XCTAssertEqual(filter("\u{1B}]0;hello\u{07}"), b("\u{1B}]0;hello\u{07}"))
    }

    // MARK: - Escape inside a DCS or APC string

    /// Ghostty's parser ends a DCS or APC string at ESC and starts a new
    /// escape sequence there (ghostty/src/terminal/parse_table.zig), so a
    /// response after that ESC is a response of its own. The filter reads it
    /// the same way: it drops the response and passes the rest.
    func testEscapeInsideAStringStartsANewSequenceAsInGhostty() {
        XCTAssertEqual(
            filter("\u{1B}Pa\u{1B}[2;1Rb\u{1B}\\"),
            b("\u{1B}Pab\u{1B}\\")
        )
        XCTAssertEqual(
            filter("\u{1B}_x\u{1B}]11;rgb:0000/0000/0000\u{07}y\u{1B}\\"),
            b("\u{1B}_xy\u{1B}\\")
        )
    }

    // MARK: - Edge cases of the port itself

    func testOversizedCSIIsPassedThroughInsteadOfHeld() {
        var f = RelayInputFilter()
        let long = "\u{1B}[" + String(repeating: "1;", count: 200)
        XCTAssertEqual(f.process(b(long)), b(long))
        XCTAssertFalse(f.hasPendingSequence)
    }

    func testDataOverloadMatchesByteOverload() {
        var f = RelayInputFilter()
        XCTAssertEqual(f.process(Data("a\u{1B}[2;1Rb".utf8)), Data("ab".utf8))
    }
}
