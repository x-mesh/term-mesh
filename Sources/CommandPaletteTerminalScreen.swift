import Foundation

struct CommandPaletteRGB: Hashable {
    let red: UInt8
    let green: UInt8
    let blue: UInt8
}

struct CommandPaletteScreenRun: Equatable {
    let start: Int
    let length: Int
    let foreground: CommandPaletteRGB?
    let background: CommandPaletteRGB?
    let hasInk: Bool
}

struct CommandPaletteScreenLine: Equatable {
    let text: String
    let runs: [CommandPaletteScreenRun]
}

struct CommandPaletteTerminalScreen: Equatable {
    let lines: [CommandPaletteScreenLine]
    let columns: Int
    let rows: Int
    let foreground: CommandPaletteRGB?
    let background: CommandPaletteRGB?
}

enum CommandPaletteVTScreenParser {
    private struct Cell: Equatable {
        var character: Character?
        var foreground: CommandPaletteRGB?
        var background: CommandPaletteRGB?
        var hasInk: Bool
    }

    private struct Pen {
        var foreground: CommandPaletteRGB?
        var background: CommandPaletteRGB?
        var inverse = false
        var concealed = false
    }

    private static let escape: Character = "\u{1B}"
    private static let bell: Character = "\u{07}"

    static func parse(_ vt: String, columns: Int, rows: Int) -> CommandPaletteTerminalScreen {
        var defaultForeground: CommandPaletteRGB?
        var defaultBackground: CommandPaletteRGB?
        var lines: [[Cell]] = []
        var cells: [Cell] = []
        var column = 0
        var pen = Pen()
        let lineWidth = max(columns, 1)

        func ensure(_ count: Int) {
            if cells.count < count {
                cells.append(contentsOf: Array(repeating: Cell(character: nil, foreground: nil, background: nil, hasInk: false), count: count - cells.count))
            }
        }

        func colors() -> (CommandPaletteRGB?, CommandPaletteRGB?) {
            guard pen.inverse else { return (pen.foreground, pen.background) }
            return (pen.background ?? defaultBackground, pen.foreground ?? defaultForeground)
        }

        func paintBlank(from start: Int, count: Int) {
            guard count > 0, start < lineWidth else { return }
            let end = min(start + count, lineWidth)
            ensure(end)
            let background = colors().1
            for index in start..<end {
                cells[index] = Cell(character: nil, foreground: nil, background: background, hasInk: false)
            }
        }

        func put(_ character: Character) {
            let width = displayWidth(of: character)
            guard column < lineWidth else { return }
            guard column + width <= lineWidth else {
                column = lineWidth
                return
            }
            ensure(column + width)
            let (foreground, background) = colors()
            let hasInk = !character.isWhitespace && !pen.concealed
            cells[column] = Cell(character: character, foreground: foreground, background: background, hasInk: hasInk)
            if width == 2, column + 1 < cells.count {
                cells[column + 1] = Cell(character: nil, foreground: foreground, background: background, hasInk: hasInk)
            }
            column += width
        }

        func applySGR(_ parameters: [Int]) {
            var index = 0
            let values = parameters.isEmpty ? [0] : parameters
            while index < values.count {
                let value = values[index]
                switch value {
                case 0:
                    pen = Pen()
                case 7:
                    pen.inverse = true
                case 27:
                    pen.inverse = false
                case 8:
                    pen.concealed = true
                case 28:
                    pen.concealed = false
                case 30...37:
                    pen.foreground = paletteColor(value - 30)
                case 90...97:
                    pen.foreground = paletteColor(value - 90 + 8)
                case 39:
                    pen.foreground = nil
                case 40...47:
                    pen.background = paletteColor(value - 40)
                case 100...107:
                    pen.background = paletteColor(value - 100 + 8)
                case 49:
                    pen.background = nil
                case 38, 48:
                    let mode = index + 1 < values.count ? values[index + 1] : -1
                    var color: CommandPaletteRGB?
                    if mode == 2, index + 4 < values.count {
                        color = CommandPaletteRGB(red: clamp(values[index + 2]), green: clamp(values[index + 3]), blue: clamp(values[index + 4]))
                        index += 4
                    } else if mode == 5, index + 2 < values.count {
                        color = paletteColor(values[index + 2])
                        index += 2
                    }
                    if value == 38 { pen.foreground = color } else { pen.background = color }
                default:
                    break
                }
                index += 1
            }
        }

        let iterator = Array(vt)
        var position = 0
        let count = iterator.count
        while position < count {
            let character = iterator[position]
            if character == escape, position + 1 < count {
                let kind = iterator[position + 1]
                if kind == "[" {
                    var end = position + 2
                    while end < count, let ascii = iterator[end].asciiValue, !(0x40...0x7E).contains(ascii) { end += 1 }
                    guard end < count else { break }
                    let body = String(iterator[(position + 2)..<end])
                    let parameters = body.split(separator: ";", omittingEmptySubsequences: false).map { part -> Int in
                        Int(part.split(separator: ":").first ?? "") ?? 0
                    }
                    let first = max(parameters.first ?? 1, 1)
                    switch iterator[end] {
                    case "m": applySGR(body.isEmpty ? [] : parameters)
                    case "C": column += first
                    case "G": column = max(first - 1, 0)
                    case "X": paintBlank(from: column, count: first)
                    case "K": paintBlank(from: column, count: lineWidth - column)
                    default: break
                    }
                    position = end + 1
                    continue
                }
                if kind == "]" {
                    var end = position + 2
                    var terminatorLength = 0
                    while end < count {
                        if iterator[end] == bell { terminatorLength = 1; break }
                        if iterator[end] == escape, end + 1 < count, iterator[end + 1] == "\\" { terminatorLength = 2; break }
                        end += 1
                    }
                    let body = String(iterator[(position + 2)..<min(end, count)])
                    if body.hasPrefix("10;") { defaultForeground = parseOSCColor(String(body.dropFirst(3))) }
                    if body.hasPrefix("11;") { defaultBackground = parseOSCColor(String(body.dropFirst(3))) }
                    position = end + terminatorLength
                    continue
                }
                position += 2
                continue
            }
            if character == "\r\n" || character == "\n" {
                lines.append(cells)
                cells = []
                column = 0
            } else if character == "\r" {
                column = 0
            } else if character == "\t" {
                column = min(lineWidth, (column / 8 + 1) * 8)
            } else if (character.asciiValue ?? 0x20) >= 0x20 {
                put(character)
            }
            position += 1
        }
        if !cells.isEmpty { lines.append(cells) }

        var screenLines = lines.suffix(max(rows, 1)).map(Self.line(from:))
        while let last = screenLines.last, last.text.isEmpty, last.runs.isEmpty { screenLines.removeLast() }
        return CommandPaletteTerminalScreen(
            lines: Array(screenLines),
            columns: columns,
            rows: rows,
            foreground: defaultForeground,
            background: defaultBackground
        )
    }

    private static func line(from cells: [Cell]) -> CommandPaletteScreenLine {
        var text = ""
        for cell in cells {
            if let character = cell.character { text.append(character) } else if !cell.hasInk { text.append(" ") }
        }
        while let last = text.last, last.isWhitespace { text.removeLast() }

        var runs: [CommandPaletteScreenRun] = []
        var start = 0
        while start < cells.count {
            let cell = cells[start]
            let foreground = cell.hasInk ? cell.foreground : nil
            var end = start + 1
            while end < cells.count {
                let next = cells[end]
                if next.hasInk != cell.hasInk || next.background != cell.background || (next.hasInk ? next.foreground : nil) != foreground { break }
                end += 1
            }
            if cell.hasInk || cell.background != nil {
                runs.append(CommandPaletteScreenRun(start: start, length: end - start, foreground: foreground, background: cell.background, hasInk: cell.hasInk))
            }
            start = end
        }
        return CommandPaletteScreenLine(text: text, runs: runs)
    }

    static func displayWidth(of character: Character) -> Int {
        guard let scalar = character.unicodeScalars.first?.value else { return 1 }
        switch scalar {
        case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
             0xA000...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60,
             0xFFE0...0xFFE6, 0x1F300...0x1F64F, 0x1F900...0x1F9FF, 0x20000...0x3FFFD:
            return 2
        default:
            return 1
        }
    }

    private static func clamp(_ value: Int) -> UInt8 {
        UInt8(max(0, min(255, value)))
    }

    private static func parseOSCColor(_ value: String) -> CommandPaletteRGB? {
        if value.hasPrefix("rgb:") {
            let parts = value.dropFirst(4).split(separator: "/")
            guard parts.count == 3 else { return nil }
            let channels = parts.compactMap { UInt8($0.prefix(2), radix: 16) }
            guard channels.count == 3 else { return nil }
            return CommandPaletteRGB(red: channels[0], green: channels[1], blue: channels[2])
        }
        if value.hasPrefix("#"), value.count == 7, let packed = UInt32(value.dropFirst(), radix: 16) {
            return CommandPaletteRGB(red: UInt8((packed >> 16) & 0xFF), green: UInt8((packed >> 8) & 0xFF), blue: UInt8(packed & 0xFF))
        }
        return nil
    }

    private static let basePalette: [CommandPaletteRGB] = [
        (0, 0, 0), (205, 49, 49), (13, 188, 121), (229, 229, 16), (36, 114, 200), (188, 63, 188), (17, 168, 205), (229, 229, 229),
        (102, 102, 102), (241, 76, 76), (35, 209, 139), (245, 245, 67), (59, 142, 234), (214, 112, 214), (41, 184, 219), (255, 255, 255)
    ].map { CommandPaletteRGB(red: $0.0, green: $0.1, blue: $0.2) }

    static func paletteColor(_ index: Int) -> CommandPaletteRGB? {
        switch index {
        case 0..<16:
            return basePalette[index]
        case 16..<232:
            let cube = index - 16
            let level: (Int) -> UInt8 = { $0 == 0 ? 0 : UInt8(55 + $0 * 40) }
            return CommandPaletteRGB(red: level(cube / 36), green: level((cube / 6) % 6), blue: level(cube % 6))
        case 232..<256:
            let gray = UInt8(8 + (index - 232) * 10)
            return CommandPaletteRGB(red: gray, green: gray, blue: gray)
        default:
            return nil
        }
    }
}
