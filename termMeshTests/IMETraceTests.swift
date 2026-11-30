import XCTest
import Carbon.HIToolbox

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// The boundary that keeps the IME trace from becoming a keylog, and the
/// distinctions the trace exists to draw.
final class IMETraceTests: XCTestCase {

    // MARK: - Never recorded

    func test_letterDigitAndPunctuationKeysAreRedacted() {
        for keyCode in [kVK_ANSI_A, kVK_ANSI_G, kVK_ANSI_K, kVK_ANSI_1, kVK_ANSI_Slash, kVK_ANSI_Grave] {
            XCTAssertEqual(IMETrace.keyLabel(keyCode: UInt16(keyCode)), "char", "keyCode \(keyCode)")
        }
    }

    func test_keypadCharacterKeysAreRedacted() {
        for keyCode in [kVK_ANSI_Keypad0, kVK_ANSI_Keypad7, kVK_ANSI_Keypad9, kVK_ANSI_KeypadDecimal, kVK_ANSI_KeypadPlus] {
            XCTAssertEqual(IMETrace.keyLabel(keyCode: UInt16(keyCode)), "char", "keyCode \(keyCode)")
        }
    }

    func test_textIsRecordedOnlyAsItsShape() {
        XCTAssertEqual(IMETrace.shape("hunter2"), "n=7,ascii=7")
        XCTAssertFalse(IMETrace.shape("hunter2").contains("hunter"))
    }

    // MARK: - Recorded

    func test_keysThatSwitchInputSourcesStayVisible() {
        // Space (Ctrl/Shift+Space), Caps Lock (한/영 on Apple keyboards),
        // the language keys of PC keyboards, and F18 (a common remap target)
        // are how a switch is triggered, so the trace must name them.
        XCTAssertEqual(IMETrace.keyLabel(keyCode: UInt16(kVK_Space)), "space")
        XCTAssertEqual(IMETrace.keyLabel(keyCode: UInt16(kVK_CapsLock)), "capsLock")
        XCTAssertEqual(IMETrace.keyLabel(keyCode: UInt16(kVK_JIS_Kana)), "jisKana")
        XCTAssertEqual(IMETrace.keyLabel(keyCode: UInt16(kVK_JIS_Eisu)), "jisEisu")
        XCTAssertEqual(IMETrace.keyLabel(keyCode: UInt16(kVK_F18)), "f18")
        XCTAssertEqual(IMETrace.keyLabel(keyCode: UInt16(kVK_Return)), "return")
        XCTAssertEqual(IMETrace.keyLabel(keyCode: UInt16(kVK_ANSI_KeypadEnter)), "keypadEnter")
    }

    func test_shapeSeparatesLooseJamoFromComposedSyllables() {
        // The symptom: `한` arriving as `ㅎ`, `ㅏ`, `ㄴ`.
        XCTAssertEqual(IMETrace.shape("한"), "n=1,syl=1")
        XCTAssertEqual(IMETrace.shape("ㅎ"), "n=1,jamo=1")
        XCTAssertEqual(IMETrace.shape("\u{1112}\u{1161}"), "n=2,jamo=2")
        XCTAssertEqual(IMETrace.shape(""), "n=0")
        XCTAssertEqual(IMETrace.shape("\u{1b}🙂"), "n=2,ctl=1,other=1")
    }

    func test_modifierLabel() {
        XCTAssertEqual(IMETrace.modsLabel([]), "-")
        XCTAssertEqual(IMETrace.modsLabel([.shift, .control]), "shift+ctrl")
        XCTAssertEqual(IMETrace.modsLabel([.capsLock]), "caps")
    }

    func test_sourceIDDropsTheApplePrefix() {
        XCTAssertEqual(IMETrace.shortSourceID("com.apple.inputmethod.Korean.2SetKorean"), "Korean.2SetKorean")
        XCTAssertEqual(IMETrace.shortSourceID("com.apple.keylayout.ABC"), "ABC")
        XCTAssertEqual(IMETrace.shortSourceID("org.youknowone.inputmethod.Gureum.han2"), "org.youknowone.inputmethod.Gureum.han2")
    }

    // MARK: - Enablement

    func test_recordingIsOffWithoutTheMarker() throws {
        guard ProcessInfo.processInfo.environment["TERMMESH_IME_TRACE"] == nil else {
            throw XCTSkip("TERMMESH_IME_TRACE is set in this environment")
        }
        if !FileManager.default.fileExists(atPath: IMETrace.markerPath) {
            XCTAssertFalse(IMETrace.isEnabled)
        }
    }
}
