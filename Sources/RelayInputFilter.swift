import Foundation

/// The relay helper's input filter (`TerminalResponseFilter` and the key
/// translations in `daemon/term-mesh-peer-relay/src/main.rs`), for relay
/// panes whose Ghostty surface runs in manual IO mode and so has no helper
/// between its encoded input and the host.
///
/// The bytes Ghostty writes for a relay pane are its key encodings and its
/// answers to queries in the host's output. A remote host must not read those
/// answers as typing, so known terminal-generated responses are dropped, and
/// kitty / modifyOtherKeys encodings the host shell would print are turned
/// into the bytes it expects. Everything else passes through unchanged.
///
/// Keep this a byte-for-byte port: `RelayInputFilterTests` repeats the Rust
/// tests with the same inputs, and a change here must change both.
struct RelayInputFilter {
    /// How long an incomplete sequence may wait for its next bytes before it
    /// is sent as user input (the helper's `SEQUENCE_FLUSH_TIMEOUT_MS`).
    static let sequenceFlushTimeoutMs = 100
    static let maxPending = 256

    private enum State {
        case ground
        case escape
        case csi
        case osc
        case oscEscape
    }

    private var state = State.ground
    private var pending: [UInt8] = []

    init() {
        pending.reserveCapacity(64)
    }

    mutating func process(_ input: Data) -> Data {
        Data(process(Array(input)))
    }

    mutating func process(_ input: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(input.count)

        for b in input {
            switch state {
            case .ground:
                if b == 0x1B {
                    pending.removeAll(keepingCapacity: true)
                    pending.append(b)
                    state = .escape
                } else {
                    out.append(b)
                }
            case .escape:
                pending.append(b)
                switch b {
                case UInt8(ascii: "["): state = .csi
                case UInt8(ascii: "]"): state = .osc
                default:
                    out.append(contentsOf: pending)
                    pending.removeAll(keepingCapacity: true)
                    state = .ground
                }
            case .csi:
                pending.append(b)
                if (0x40...0x7E).contains(b) {
                    if let replacement = Self.translateCSIInput(pending) {
                        out.append(contentsOf: replacement)
                    } else if !Self.isCSIResponse(pending) {
                        out.append(contentsOf: pending)
                    }
                    pending.removeAll(keepingCapacity: true)
                    state = .ground
                } else if !(0x20...0x3F).contains(b) || pending.count > Self.maxPending {
                    out.append(contentsOf: pending)
                    pending.removeAll(keepingCapacity: true)
                    state = .ground
                }
            case .osc:
                if b == 0x07 {
                    if !Self.isOSCResponse(pending) {
                        out.append(contentsOf: pending)
                        out.append(0x07)
                    }
                    pending.removeAll(keepingCapacity: true)
                    state = .ground
                } else if b == 0x1B {
                    state = .oscEscape
                } else {
                    pending.append(b)
                    if pending.count > Self.maxPending {
                        out.append(contentsOf: pending)
                        pending.removeAll(keepingCapacity: true)
                        state = .ground
                    }
                }
            case .oscEscape:
                if b == UInt8(ascii: "\\") {
                    if !Self.isOSCResponse(pending) {
                        out.append(contentsOf: pending)
                        out.append(contentsOf: [0x1B, UInt8(ascii: "\\")])
                    }
                } else {
                    out.append(contentsOf: pending)
                    out.append(0x1B)
                    out.append(b)
                }
                pending.removeAll(keepingCapacity: true)
                state = .ground
            }
        }
        return out
    }

    /// True while an incomplete escape sequence is held. A response can be
    /// split between writes, or lose its terminator; held forever, it would
    /// absorb every later key, so the caller flushes it after
    /// `sequenceFlushTimeoutMs`.
    var hasPendingSequence: Bool {
        state != .ground && !pending.isEmpty
    }

    /// The held bytes, sent as user input once their wait expires. In
    /// `oscEscape` the possible ST-leading Escape is not in `pending`, so it
    /// is added back.
    mutating func flushPendingSequence() -> [UInt8] {
        guard hasPendingSequence else { return [] }
        var drained = pending
        pending.removeAll(keepingCapacity: true)
        if state == .oscEscape { drained.append(0x1B) }
        state = .ground
        return drained
    }

    // MARK: - CSI

    private static func isDigitOrSemicolon(_ b: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(b) || b == UInt8(ascii: ";")
    }

    static func isCSIResponse(_ seq: [UInt8]) -> Bool {
        guard seq.count >= 3, seq[0] == 0x1B, seq[1] == UInt8(ascii: "[") else { return false }
        let body = seq[2..<(seq.count - 1)]
        switch seq[seq.count - 1] {
        // FocusIn / FocusOut.
        case UInt8(ascii: "I"), UInt8(ascii: "O"):
            return body.isEmpty
        // Cursor Position Report.
        case UInt8(ascii: "R"):
            return !body.isEmpty && body.allSatisfy(isDigitOrSemicolon)
        // Device Status Report.
        case UInt8(ascii: "n"):
            return !body.isEmpty && body.allSatisfy { isDigitOrSemicolon($0) || $0 == UInt8(ascii: "?") }
        // Primary / secondary Device Attributes.
        case UInt8(ascii: "c"):
            guard let first = body.first, first == UInt8(ascii: "?") || first == UInt8(ascii: ">") else {
                return false
            }
            return body.dropFirst().allSatisfy(isDigitOrSemicolon)
        // Kitty keyboard state report: CSI ? flags u.
        case UInt8(ascii: "u"):
            guard body.first == UInt8(ascii: "?") else { return false }
            let rest = body.dropFirst()
            return !rest.isEmpty && rest.allSatisfy(isDigitOrSemicolon)
        // Window reports (8;rows;cols t and friends). A `;` is required so
        // CSI 22 t / CSI 23 t, which are commands, pass.
        case UInt8(ascii: "t"):
            return body.contains(UInt8(ascii: ";")) && body.allSatisfy(isDigitOrSemicolon)
        default:
            return false
        }
    }

    static func translateCSIInput(_ seq: [UInt8]) -> [UInt8]? {
        guard seq.count >= 4, seq[0] == 0x1B, seq[1] == UInt8(ascii: "["), let final = seq.last else {
            return nil
        }
        guard final == UInt8(ascii: "u") else {
            // modifyOtherKeys Shift+Enter.
            if seq == Array("\u{1B}[27;2;13~".utf8) { return [0x0A] }
            return translateKittySpecialCSIInput(seq)
        }
        let body = Array(seq[2..<(seq.count - 1)])
        let parts = body.split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false)
        guard let first = parts.first,
              let codepoint = parseASCIIUInt32(firstColonPart(Array(first))),
              let (modifiers, eventType) = parseModifiersAndEvent(parts.count > 1 ? Array(parts[1]) : nil)
        else { return nil }
        // Key release events are not text.
        if eventType == 3 { return [] }
        if let eventType, eventType != 1, eventType != 2 { return nil }
        if modifiers == 1, let byte = controlKeyByte(codepoint) { return [byte] }
        // Shift+Enter inserts a newline.
        if modifiers == 2, codepoint == 13 { return [0x0A] }
        // Ctrl is bit 2 of the 1-based modifier flags.
        if modifiers == 0 || ((modifiers - 1) & 0b100) == 0 { return nil }
        guard let letter = ctrlLetter(fromCodepoint: codepoint) else { return nil }
        return [letter - UInt8(ascii: "a") + 1]
    }

    private static func translateKittySpecialCSIInput(_ seq: [UInt8]) -> [UInt8]? {
        guard let final = seq.last else { return nil }
        let body = Array(seq[2..<(seq.count - 1)])
        let parts = body.split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false)
        guard let first = parts.first,
              let key = parseASCIIUInt32(firstColonPart(Array(first))),
              let (_, eventType) = parseModifiersAndEvent(parts.count > 1 ? Array(parts[1]) : nil),
              isKittySpecialKey(final: final, key: key)
        else { return nil }
        // Arrow and tilde key releases would move a selection twice.
        if eventType == 3 { return [] }
        return nil
    }

    private static func isKittySpecialKey(final: UInt8, key: UInt32) -> Bool {
        switch final {
        case UInt8(ascii: "A"), UInt8(ascii: "B"), UInt8(ascii: "C"), UInt8(ascii: "D"),
             UInt8(ascii: "F"), UInt8(ascii: "H"), UInt8(ascii: "P"), UInt8(ascii: "Q"),
             UInt8(ascii: "S"):
            return key == 1
        case UInt8(ascii: "~"):
            return [2, 3, 5, 6, 13, 15, 17, 18, 19, 20, 21, 23, 24].contains(key)
        default:
            return false
        }
    }

    private static func firstColonPart(_ bytes: [UInt8]) -> [UInt8] {
        guard let index = bytes.firstIndex(of: UInt8(ascii: ":")) else { return bytes }
        return Array(bytes[..<index])
    }

    private static func parseModifiersAndEvent(_ bytes: [UInt8]?) -> (UInt32, UInt32?)? {
        guard let bytes else { return (1, nil) }
        guard let colon = bytes.firstIndex(of: UInt8(ascii: ":")) else {
            guard let modifiers = parseASCIIUInt32(bytes) else { return nil }
            return (modifiers, nil)
        }
        guard let event = parseASCIIUInt32(Array(bytes[(colon + 1)...])),
              let modifiers = parseASCIIUInt32(Array(bytes[..<colon]))
        else { return nil }
        return (modifiers, event)
    }

    private static func controlKeyByte(_ codepoint: UInt32) -> UInt8? {
        switch codepoint {
        case 9: return 0x09
        case 13: return 0x0D
        case 27: return 0x1B
        case 127: return 0x7F
        default: return nil
        }
    }

    private static func parseASCIIUInt32(_ bytes: [UInt8]) -> UInt32? {
        guard !bytes.isEmpty else { return nil }
        var value: UInt32 = 0
        for b in bytes {
            guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(b) else { return nil }
            let (times, overflow1) = value.multipliedReportingOverflow(by: 10)
            let (sum, overflow2) = times.addingReportingOverflow(UInt32(b - UInt8(ascii: "0")))
            guard !overflow1, !overflow2 else { return nil }
            value = sum
        }
        return value
    }

    /// Korean 2-set IME can make Ghostty encode a physical Ctrl+key as the
    /// Hangul jamo on that key; those map back to the QWERTY letter.
    private static let jamoLetters: [UInt32: Character] = [
        0x3142: "q", 0x3143: "q", 0x3148: "w", 0x3149: "w",
        0x3137: "e", 0x3138: "e", 0x3131: "r", 0x3132: "r",
        0x3145: "t", 0x3146: "t", 0x315B: "y", 0x3155: "u",
        0x3151: "i", 0x3150: "o", 0x3152: "o", 0x3154: "p",
        0x3156: "p", 0x3141: "a", 0x3134: "s", 0x3147: "d",
        0x3139: "f", 0x314E: "g", 0x3157: "h", 0x3153: "j",
        0x314F: "k", 0x3163: "l", 0x314B: "z", 0x314C: "x",
        0x314A: "c", 0x314D: "v", 0x3160: "b", 0x315C: "n",
        0x3161: "m",
    ]

    private static func ctrlLetter(fromCodepoint codepoint: UInt32) -> UInt8? {
        switch codepoint {
        case UInt32(UInt8(ascii: "a"))...UInt32(UInt8(ascii: "z")):
            return UInt8(codepoint)
        case UInt32(UInt8(ascii: "A"))...UInt32(UInt8(ascii: "Z")):
            return UInt8(codepoint) + 0x20
        default:
            return jamoLetters[codepoint]?.asciiValue
        }
    }

    // MARK: - OSC

    static func isOSCResponse(_ seqWithoutTerminator: [UInt8]) -> Bool {
        guard seqWithoutTerminator.count >= 4,
              seqWithoutTerminator[0] == 0x1B,
              seqWithoutTerminator[1] == UInt8(ascii: "]")
        else { return false }
        let payload = seqWithoutTerminator[2...]
        // Title and icon-label reports (OSC l / OSC L) carry screen text that
        // the host would run as a command. They have no `;`, so they are
        // checked before the split below.
        if let first = payload.first, first == UInt8(ascii: "l") || first == UInt8(ascii: "L") {
            return true
        }
        guard let semi = payload.firstIndex(of: UInt8(ascii: ";")) else { return false }
        let ps = Array(payload[..<semi])
        let value = Array(payload[(semi + 1)...])
        func isColor(_ v: [UInt8]) -> Bool {
            v.starts(with: Array("rgb:".utf8)) || v.starts(with: Array("rgba:".utf8))
        }
        switch String(decoding: ps, as: UTF8.self) {
        // Color reports for OSC 10..19.
        case "10", "11", "12", "13", "14", "15", "16", "17", "18", "19":
            return isColor(value)
        // Palette reply: OSC 4 ; n ; rgb:...
        case "4":
            guard let second = value.firstIndex(of: UInt8(ascii: ";")) else { return false }
            return isColor(Array(value[(second + 1)...]))
        // Clipboard read replies would leak the local clipboard to the host.
        case "52", "5522":
            return true
        // Program status support answer. A report (`state=...`) is output,
        // never a reply, so only the `?` form is dropped.
        case "7501":
            return value.first == UInt8(ascii: "?")
        default:
            return false
        }
    }
}
