import Foundation
import SwiftUI
import AppKit
import Metal
import QuartzCore
import Combine
import Darwin
import Sentry
import Bonsplit
import IOSurface
import os

// MARK: - NSTextInputClient

extension GhosttyNSView: NSTextInputClient {
    fileprivate func sendTextToSurface(_ chars: String) {
        guard let surface = surface else { return }
#if DEBUG
        termMeshWriteChildExitProbe(
            [
                "probeInsertTextCharsHex": termMeshScalarHex(chars),
                "probeInsertTextSurfaceId": terminalSurface?.id.uuidString ?? "",
            ],
            increments: ["probeInsertTextCount": 1]
        )
#endif
        chars.withCString { ptr in
            var keyEvent = ghostty_input_key_s()
            keyEvent.action = GHOSTTY_ACTION_PRESS
            keyEvent.keycode = 0
            keyEvent.mods = GHOSTTY_MODS_NONE
            keyEvent.consumed_mods = GHOSTTY_MODS_NONE
            keyEvent.text = ptr
            keyEvent.composing = false
            _ = ghostty_surface_key(surface, keyEvent)
        }
    }

    func hasMarkedText() -> Bool {
        return markedText.length > 0
    }

    func markedRange() -> NSRange {
        guard markedText.length > 0 else { return NSRange(location: NSNotFound, length: 0) }
        return NSRange(location: 0, length: markedText.length)
    }

    func selectedRange() -> NSRange {
        return NSRange(location: NSNotFound, length: 0)
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        switch string {
        case let v as NSAttributedString:
            markedText = NSMutableAttributedString(attributedString: v)
        case let v as String:
            markedText = NSMutableAttributedString(string: v)
        default:
            break
        }
        if IMETrace.isEnabled {
            let replacement = replacementRange.location == NSNotFound
                ? "none" : "\(replacementRange.location),\(replacementRange.length)"
            IMETrace.record("ime.setMarked", surface: terminalSurface?.id, [
                "shape=\(IMETrace.shape(markedText.string))",
                "inKey=\(keyTextAccumulator != nil ? 1 : 0)",
                "sel=\(selectedRange.location),\(selectedRange.length)",
                "repl=\(replacement)",
            ])
        }

        // If we're not in a keyDown event, sync preedit immediately.
        // This can happen due to external events like changing keyboard layouts
        // while composing.
        if keyTextAccumulator == nil {
            syncPreedit()
        }
    }

    func unmarkText() {
        if markedText.length > 0 {
            if IMETrace.isEnabled {
                IMETrace.record("ime.unmark", surface: terminalSurface?.id, [
                    "shape=\(IMETrace.shape(markedText.string))",
                    "inKey=\(keyTextAccumulator != nil ? 1 : 0)",
                ])
            }
            markedText.mutableString.setString("")
            syncPreedit()
        }
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        return []
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        return nil
    }

    func characterIndex(for point: NSPoint) -> Int {
        return 0
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window = self.window else {
            return NSRect(x: frame.origin.x, y: frame.origin.y, width: 0, height: 0)
        }

        // Use Ghostty's IME point API for accurate cursor position if available.
        var x: Double = 0
        var y: Double = 0
        var w: Double = cellSize.width
        var h: Double = cellSize.height
#if DEBUG
        if let override = imePointOverrideForTesting {
            x = override.x
            y = override.y
            w = override.width
            h = override.height
        } else if let surface = surface {
            ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        }
#else
        if let surface = surface {
            ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        }
#endif

        let winRect = convert(cursorViewRect(x: x, y: y, width: w, height: h), to: nil)
        return window.convertToScreen(winRect)
    }

    /// The cursor cell in window coordinates, or nil when the view has no
    /// surface or is not in a window.
    func cursorRectInWindow() -> NSRect? {
        guard window != nil, let surface else { return nil }
        var x: Double = 0
        var y: Double = 0
        var w: Double = 0
        var h: Double = 0
        ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        // Ghostty reports the middle of the cell's bottom edge, in points, from
        // the top-left; `cellSize` is in backing pixels.
        let cell = convertFromBacking(cellSize)
        let rect = NSRect(x: x - cell.width / 2, y: frame.size.height - y, width: cell.width, height: h)
        return convert(rect, to: nil)
    }

    /// Ghostty reports the cursor with a top-left origin; AppKit views use
    /// bottom-left.
    private func cursorViewRect(x: Double, y: Double, width: Double, height: Double) -> NSRect {
        NSRect(
            x: x,
            y: frame.size.height - y,
            width: width,
            height: max(height, cellSize.height)
        )
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        guard NSApp.currentEvent != nil else {
            if IMETrace.isEnabled {
                let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
                IMETrace.record("ime.insert.dropped", surface: terminalSurface?.id, [
                    "shape=\(IMETrace.shape(text))", "reason=noCurrentEvent",
                ])
            }
            return
        }

        // Get the string value
        var chars = ""
        switch string {
        case let v as NSAttributedString:
            chars = v.string
        case let v as String:
            chars = v
        default:
            return
        }

        if IMETrace.isEnabled {
            IMETrace.record("ime.insert", surface: terminalSurface?.id, [
                "shape=\(IMETrace.shape(chars))",
                "inKey=\(keyTextAccumulator != nil ? 1 : 0)",
                "markedBefore=\(markedText.length > 0 ? 1 : 0)",
                "repl=\(replacementRange.location == NSNotFound ? "none" : "\(replacementRange.location),\(replacementRange.length)")",
            ])
        }

        // Clear marked text since we're inserting
        unmarkText()

        // If we have an accumulator, we're in a keyDown event - accumulate the text
        if keyTextAccumulator != nil {
            keyTextAccumulator?.append(chars)
            return
        }

        // Otherwise send directly to the terminal
        sendTextToSurface(chars)
    }
}

extension GhosttyNSView {
    /// Sync the preedit state based on the markedText value to libghostty.
    /// This tells Ghostty about IME composition text so it can render the
    /// preedit overlay (e.g. for Korean, Japanese, Chinese input).
    func syncPreedit(clearIfNeeded: Bool = true) {
        guard let surface = surface else { return }

        if markedText.length > 0 {
            let str = markedText.string
            let len = str.utf8CString.count
            if len > 0 {
                str.withCString { ptr in
                    // Subtract 1 for the null terminator
                    ghostty_surface_preedit(surface, ptr, UInt(len - 1))
                }
            }
        } else if clearIfNeeded {
            // If we had marked text before but don't now, we're no longer
            // in a preedit state so we can clear it.
            ghostty_surface_preedit(surface, nil, 0)
        }
    }
}
