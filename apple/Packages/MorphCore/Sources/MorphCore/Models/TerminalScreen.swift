import Foundation

/// A color a terminal cell is drawn in.
public enum TerminalColor: Sendable, Equatable, Hashable {
    /// The terminal's own foreground or background.
    case `default`
    /// One of the eight ANSI colors, 0 through 7 (SGR 30-37 and 40-47).
    case standard(UInt8)
    /// One of the eight bright ANSI colors, 0 through 7 standing for palette colors 8 through 15 (SGR 90-97, 100-107).
    case bright(UInt8)
    /// A color of the xterm 256-color palette (SGR 38;5;n and 48;5;n).
    case palette256(UInt8)
    /// A true color (SGR 38;2;r;g;b and 48;2;r;g;b).
    case rgb(UInt8, UInt8, UInt8)

    /// The color's index in the 256-color palette, nil for the default color and true colors.
    public var paletteIndex: Int? {
        switch self {
        case .default, .rgb:
            return nil
        case .standard(let n):
            return Int(n & 7)
        case .bright(let n):
            return 8 + Int(n & 7)
        case .palette256(let n):
            return Int(n)
        }
    }

    /// The red, green and blue a palette index stands for in xterm's default palette.
    public static func xtermRGB(paletteIndex index: Int) -> (red: UInt8, green: UInt8, blue: UInt8) {
        let clamped = min(max(index, 0), 255)
        let base16: [(UInt8, UInt8, UInt8)] = [
            (0, 0, 0), (205, 0, 0), (0, 205, 0), (205, 205, 0), (0, 0, 238), (205, 0, 205), (0, 205, 205), (229, 229, 229),
            (127, 127, 127), (255, 0, 0), (0, 255, 0), (255, 255, 0), (92, 92, 255), (255, 0, 255), (0, 255, 255), (255, 255, 255),
        ]
        if clamped < 16 {
            let c = base16[clamped]
            return (c.0, c.1, c.2)
        }
        if clamped < 232 {
            let cube = clamped - 16
            let steps: [UInt8] = [0, 95, 135, 175, 215, 255]
            return (steps[cube / 36], steps[(cube / 6) % 6], steps[cube % 6])
        }
        let gray = UInt8(8 + (clamped - 232) * 10)
        return (gray, gray, gray)
    }

    /// The red, green and blue to draw, nil for the default color, which the view's theme decides.
    public var resolvedRGB: (red: UInt8, green: UInt8, blue: UInt8)? {
        if case let .rgb(r, g, b) = self {
            return (r, g, b)
        }
        return paletteIndex.map(Self.xtermRGB(paletteIndex:))
    }
}

/// How a terminal cell is drawn: its colors and the SGR attributes a view renders.
public struct TerminalCellStyle: Sendable, Equatable, Hashable {
    public var fg: TerminalColor
    public var bg: TerminalColor
    public var bold: Bool
    public var dim: Bool
    public var italic: Bool
    public var underline: Bool
    public var inverse: Bool

    public static let `default` = TerminalCellStyle()

    public init(
        fg: TerminalColor = .default,
        bg: TerminalColor = .default,
        bold: Bool = false,
        dim: Bool = false,
        italic: Bool = false,
        underline: Bool = false,
        inverse: Bool = false
    ) {
        self.fg = fg
        self.bg = bg
        self.bold = bold
        self.dim = dim
        self.italic = italic
        self.underline = underline
        self.inverse = inverse
    }

    public var foreground: TerminalColor { fg }
    public var background: TerminalColor { bg }
}

/// A run of characters on a line that share a style.
public struct TerminalStyledSpan: Sendable, Equatable {
    public let text: String
    public let style: TerminalCellStyle
    /// The OSC 8 hyperlink the characters carry, if any.
    public let hyperlink: String?

    public init(text: String, style: TerminalCellStyle, hyperlink: String? = nil) {
        self.text = text
        self.style = style
        self.hyperlink = hyperlink
    }
}

/// One row of the terminal as a view draws it.
public struct TerminalStyledLine: Sendable, Equatable {
    public let spans: [TerminalStyledSpan]
    /// The row scrolled off the top of the screen.
    public let isScrollback: Bool

    public init(spans: [TerminalStyledSpan], isScrollback: Bool) {
        self.spans = spans
        self.isScrollback = isScrollback
    }

    public var text: String {
        spans.map(\.text).joined()
    }
}

/// Which mouse events a full-screen program asked the terminal to report (DECSET 1000, 1002 and 1003).
public enum TerminalMouseMode: String, Sendable, Equatable {
    case none
    /// Button presses and releases (1000).
    case x10
    /// Presses, releases and moves while a button is down (1002).
    case buttonEvent
    /// Every move as well (1003).
    case anyEvent
}

/// Where a search query was found: a line of `styledLines()` and a range of its text in UTF-16 units.
public struct TerminalSearchMatch: Sendable, Equatable {
    public let lineIndex: Int
    public let utf16Location: Int
    public let utf16Length: Int

    public init(lineIndex: Int, utf16Location: Int, utf16Length: Int) {
        self.lineIndex = lineIndex
        self.utf16Location = utf16Location
        self.utf16Length = utf16Length
    }
}

/// What a link in the terminal opens.
public enum TerminalLinkKind: Sendable, Equatable {
    case url
    /// A file, with the line a compiler or test runner pointed at.
    case filePath(path: String, line: Int?)
}

/// A link on a line of `styledLines()`: an OSC 8 hyperlink, a web address or a file path, with its range in UTF-16
/// units. The range covers what the line shows, such as a file path's `:line` suffix.
public struct TerminalLinkMatch: Sendable, Equatable, Identifiable {
    public let id: String
    public let lineIndex: Int
    public let utf16Location: Int
    public let utf16Length: Int
    /// The address or path to open.
    public let target: String
    public let kind: TerminalLinkKind

    public init(lineIndex: Int, utf16Location: Int, utf16Length: Int, target: String, kind: TerminalLinkKind) {
        self.id = "\(lineIndex):\(utf16Location)"
        self.lineIndex = lineIndex
        self.utf16Location = utf16Location
        self.utf16Length = utf16Length
        self.target = target
        self.kind = kind
    }

    func overlaps(_ other: TerminalLinkMatch) -> Bool {
        lineIndex == other.lineIndex
            && utf16Location < other.utf16Location + other.utf16Length
            && other.utf16Location < utf16Location + utf16Length
    }
}

/// What a terminal shows for a shell session. A shell's line editor redraws the line being typed by moving the
/// cursor, so output is applied the way a terminal applies it, on rows as wide as the session where a character
/// overwrites the one under the cursor. Cells keep their SGR colors and attributes, full-screen programs get the
/// alternate screen, scroll regions and mouse reporting, OSC 8 hyperlinks stay on their cells, and rows that scroll
/// off the top of the main screen are kept, as text and as styled rows.
public struct TerminalScreen: Sendable {
    public private(set) var columns: Int
    public private(set) var rows: Int

    private struct Cell: Sendable, Equatable {
        var character: Character
        var style: TerminalCellStyle
        var hyperlink: String? = nil
    }

    private struct Row: Sendable {
        var cells: [Cell] = []
        /// The row holds the rest of the line above it, which ran past the last column.
        var continuesLine = false
    }

    private struct Position: Sendable {
        var row = 0
        var column = 0
    }

    /// The main screen while the alternate screen is up.
    private struct Buffer: Sendable {
        var screen: [Row]
        var cursor: Position
        var savedCursor: Position
        var savedStyle: TerminalCellStyle
        var wrapPending: Bool
        var scrollTop: Int
        var scrollBottom: Int
    }

    /// Fills the second cell of a character that takes two columns.
    private static let wideTail: Character = "\u{0}"
    private static let blank = Cell(character: " ", style: .default)
    /// Scrolled-off text past this many UTF-8 bytes loses its oldest lines.
    private static let scrollbackLimit = 64_000
    /// Styled scrolled-off rows past this many lose the oldest ones.
    private static let styledScrollbackLimit = 1_000
    /// An escape sequence this long without its end is dropped.
    private static let escapeLimit = 4_096

    private var scrollback = ""
    private var hasScrollback = false
    private var styledScrollback: [Row] = []
    private var screen = [Row()]
    private var cursor = Position()
    private var savedCursor = Position()
    private var savedStyle = TerminalCellStyle.default
    /// The last column is printed, so the next character starts the next row.
    private var wrapPending = false
    /// The start of an escape sequence the output so far ended inside.
    private var unfinishedEscape = ""
    /// The style the next printed character takes.
    private var style = TerminalCellStyle.default
    /// The OSC 8 hyperlink the next printed character takes.
    private var hyperlink: String?
    /// The rows that scroll, top and bottom included.
    private var scrollTop = 0
    private var scrollBottom: Int
    private var mainBuffer: Buffer?
    public private(set) var cursorVisible = true
    /// The mouse events the program asked to hear about.
    public private(set) var mouseTrackingMode: TerminalMouseMode = .none
    /// Mouse events go out in the SGR form (DECSET 1006), which has no limit on columns and rows.
    public private(set) var sgrMouseMode = false

    public init(columns: Int, rows: Int) {
        self.columns = max(columns, 2)
        self.rows = max(rows, 2)
        self.scrollBottom = max(rows, 2) - 1
    }

    /// The cursor's row on the screen, from 0 at the top.
    public var cursorRow: Int { cursor.row }
    /// The cursor's column, from 0 at the left.
    public var cursorColumn: Int { cursor.column }
    /// A full-screen program such as vim or htop has the alternate screen up.
    public var isAlternateScreen: Bool { mainBuffer != nil }

    /// The scrolled-off lines, then the screen's rows down to the last one with text. A line that wrapped onto the
    /// next row reads as one line. With the alternate screen up, only its rows.
    public var text: String {
        let alternate = isAlternateScreen
        var out = alternate ? "" : scrollback
        let hasBack = alternate ? false : hasScrollback
        guard let last = screen.lastIndex(where: { !$0.cells.isEmpty }) else { return out }
        for index in 0...last {
            if (index > 0 || hasBack) && !screen[index].continuesLine {
                out += "\n"
            }
            out += rowText(at: index)
        }
        return out
    }

    /// The rows a view draws: the styled scrolled-off rows, then the screen's rows down to the last one with text or
    /// the cursor. With the alternate screen up, its rows only, all of them. Neighboring cells with the same style
    /// make one span, and blanks at the end of a row with no background are left out.
    public func styledLines() -> [TerminalStyledLine] {
        var lines: [TerminalStyledLine] = []
        if isAlternateScreen {
            lines.reserveCapacity(rows)
            for index in 0..<rows {
                lines.append(Self.styledLine(index < screen.count ? screen[index] : Row(), isScrollback: false))
            }
            return lines
        }
        lines.reserveCapacity(styledScrollback.count + screen.count)
        for row in styledScrollback {
            lines.append(Self.styledLine(row, isScrollback: true))
        }
        let lastText = screen.lastIndex(where: { !$0.cells.isEmpty }) ?? 0
        let last = min(max(lastText, cursor.row), max(screen.count - 1, 0))
        for index in 0...last {
            lines.append(Self.styledLine(screen[index], isScrollback: false))
        }
        return lines
    }

    private static func styledLine(_ row: Row, isScrollback: Bool) -> TerminalStyledLine {
        var end = row.cells.count
        while end > 0, row.cells[end - 1].character == " " || row.cells[end - 1].character == wideTail,
              row.cells[end - 1].style.bg == .default, !row.cells[end - 1].style.inverse {
            end -= 1
        }
        var spans: [TerminalStyledSpan] = []
        var text = ""
        var current: (style: TerminalCellStyle, hyperlink: String?)?
        for cell in row.cells[0..<end] where cell.character != wideTail {
            if cell.style != current?.style || cell.hyperlink != current?.hyperlink {
                if let current, !text.isEmpty {
                    spans.append(TerminalStyledSpan(text: text, style: current.style, hyperlink: current.hyperlink))
                }
                text = ""
                current = (cell.style, cell.hyperlink)
            }
            text.append(cell.character)
        }
        if let current, !text.isEmpty {
            spans.append(TerminalStyledSpan(text: text, style: current.style, hyperlink: current.hyperlink))
        }
        return TerminalStyledLine(spans: spans, isScrollback: isScrollback)
    }

    /// Applies a piece of the session's output. An escape sequence cut off at the end waits for the next piece.
    public mutating func write(_ output: String) {
        let characters = Array(unfinishedEscape + output)
        unfinishedEscape = ""
        var index = 0
        while index < characters.count {
            guard characters[index] == "\u{1B}" else {
                apply(characters[index])
                index += 1
                continue
            }
            guard let next = applyEscape(characters, at: index) else {
                if characters.count - index <= Self.escapeLimit {
                    unfinishedEscape = String(characters[index...])
                }
                return
            }
            index = next
        }
    }

    /// Takes the session's new size. Rows are cut to the new width, and rows that no longer fit go to the scrolled-off
    /// lines on the main screen, keeping the cursor's row on screen. The scroll region goes back to the whole screen.
    public mutating func resize(columns newColumns: Int, rows newRows: Int) {
        let width = max(newColumns, 2)
        let height = max(newRows, 2)
        guard width != columns || height != rows else { return }
        columns = width
        rows = height

        var active = screen
        var activeCursor = cursor
        fit(&active, cursor: &activeCursor, keepInScrollback: !isAlternateScreen)
        screen = active
        cursor = activeCursor
        savedCursor = Self.clamp(savedCursor, columns: width, rows: height)
        if var main = mainBuffer {
            var mainScreen = main.screen
            var mainCursor = main.cursor
            fit(&mainScreen, cursor: &mainCursor, keepInScrollback: true)
            main.screen = mainScreen
            main.cursor = mainCursor
            main.savedCursor = Self.clamp(main.savedCursor, columns: width, rows: height)
            main.scrollTop = 0
            main.scrollBottom = height - 1
            main.wrapPending = false
            mainBuffer = main
        }
        scrollTop = 0
        scrollBottom = height - 1
        wrapPending = false
    }

    private mutating func fit(_ buffer: inout [Row], cursor position: inout Position, keepInScrollback: Bool) {
        for index in buffer.indices where buffer[index].cells.count > columns {
            buffer[index].cells.removeSubrange(columns...)
            // A wide character cut in half by the new edge is gone.
            if let last = buffer[index].cells.last, Self.width(of: last.character) == 2 {
                buffer[index].cells[columns - 1] = Self.blank
            }
        }
        while buffer.count > rows, buffer.count - 1 > position.row, buffer.last?.cells.isEmpty == true {
            buffer.removeLast()
        }
        while buffer.count > rows {
            let top = buffer.removeFirst()
            if keepInScrollback {
                pushScrollback(top, continued: buffer.first?.continuesLine ?? false)
            }
            position.row -= 1
        }
        position = Self.clamp(position, columns: columns, rows: rows)
        if buffer.isEmpty {
            buffer = [Row()]
        }
        while buffer.count <= position.row {
            buffer.append(Row())
        }
    }

    private static func clamp(_ position: Position, columns: Int, rows: Int) -> Position {
        Position(row: min(max(position.row, 0), rows - 1), column: min(max(position.column, 0), columns - 1))
    }

    /// Columns a character takes, as a shell counts them: two for wide East Asian characters and emoji, none for
    /// controls, marks and format characters, one otherwise.
    static func width(of character: Character) -> Int {
        guard let scalar = character.unicodeScalars.first else { return 0 }
        switch scalar.value {
        case 0..<0x20, 0x7F..<0xA0:
            return 0
        case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA000...0xA4CF,
             0xA960...0xA97F, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE10...0xFE19, 0xFE30...0xFE6F, 0xFF00...0xFF60,
             0xFFE0...0xFFE6, 0x20000...0x3FFFD:
            return 2
        default:
            break
        }
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format:
            return 0
        default:
            return scalar.properties.isEmojiPresentation ? 2 : 1
        }
    }

    private mutating func apply(_ character: Character) {
        switch character {
        case "\r\n":
            cursor.column = 0
            lineFeed()
        case "\r":
            cursor.column = 0
            wrapPending = false
        case "\n", "\u{0B}", "\u{0C}":
            lineFeed()
        case "\u{08}":
            moveCursor(row: cursor.row, column: cursor.column - 1)
        case "\t":
            moveCursor(row: cursor.row, column: (cursor.column / 8 + 1) * 8)
        default:
            let width = Self.width(of: character)
            if width > 0 {
                put(character, width: width)
            }
        }
    }

    private mutating func put(_ character: Character, width: Int) {
        if wrapPending || cursor.column + width > columns {
            cursor.column = 0
            lineFeed()
            screen[cursor.row].continuesLine = true
        }
        let start = cursor.column
        let end = start + width
        if screen[cursor.row].cells.count < end {
            screen[cursor.row].cells.append(contentsOf: repeatElement(Self.blank, count: end - screen[cursor.row].cells.count))
        }
        breakWideCharacters(row: cursor.row, start..<end)
        screen[cursor.row].cells[start] = Cell(character: character, style: style, hyperlink: hyperlink)
        if width == 2 {
            screen[cursor.row].cells[start + 1] = Cell(character: Self.wideTail, style: style, hyperlink: hyperlink)
        }
        if end >= columns {
            cursor.column = columns - 1
            wrapPending = true
        } else {
            cursor.column = end
        }
    }

    /// Applies the escape sequence at start and returns the index after it, or nil when the output ends inside it.
    private mutating func applyEscape(_ characters: [Character], at start: Int) -> Int? {
        var index = start + 1
        guard index < characters.count else { return nil }
        switch characters[index] {
        case "[":
            // Parameters, then a final character from @ to ~.
            index += 1
            var body = ""
            while index < characters.count {
                let character = characters[index]
                guard let byte = character.asciiValue, (0x20...0x7E).contains(byte) else {
                    // A control character cancels the sequence and takes effect itself.
                    return index
                }
                if byte >= 0x40 {
                    applyControlSequence(body, final: character)
                    return index + 1
                }
                body.append(character)
                index += 1
            }
            return nil
        case "]", "P", "X", "^", "_":
            // A string such as a window title or an OSC 8 hyperlink, ended by BEL or ESC \. Another escape cuts it
            // off without effect.
            let isOperatingSystemCommand = characters[index] == "]"
            index += 1
            let bodyStart = index
            while index < characters.count {
                switch characters[index] {
                case "\u{07}":
                    if isOperatingSystemCommand {
                        applyOperatingSystemCommand(String(characters[bodyStart..<index]))
                    }
                    return index + 1
                case "\u{1B}":
                    guard index + 1 < characters.count else { return nil }
                    guard characters[index + 1] == "\\" else { return index }
                    if isOperatingSystemCommand {
                        applyOperatingSystemCommand(String(characters[bodyStart..<index]))
                    }
                    return index + 2
                default:
                    index += 1
                }
            }
            return nil
        default:
            // Characters from space to /, then a final character.
            while index < characters.count, let byte = characters[index].asciiValue, (0x20...0x2F).contains(byte) {
                index += 1
            }
            guard index < characters.count else { return nil }
            guard let byte = characters[index].asciiValue, (0x30...0x7E).contains(byte) else { return index }
            if index == start + 1 {
                applyEscapeFinal(characters[index])
            }
            return index + 1
        }
    }

    /// OSC 8 (`8;params;uri`) starts a hyperlink and an empty uri ends it. Other commands, such as window titles,
    /// leave the screen as it is.
    private mutating func applyOperatingSystemCommand(_ body: String) {
        let parts = body.split(separator: ";", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "8" else { return }
        hyperlink = parts[2].isEmpty ? nil : String(parts[2])
    }

    private mutating func applyEscapeFinal(_ final: Character) {
        switch final {
        case "7":
            saveCursor()
        case "8":
            restoreCursor()
        case "D":
            lineFeed()
        case "E":
            cursor.column = 0
            lineFeed()
        case "M":
            reverseIndex()
        case "c":
            self = TerminalScreen(columns: columns, rows: rows)
        default:
            break
        }
    }

    private mutating func applyControlSequence(_ body: String, final: Character) {
        if body.hasPrefix("?") {
            if final == "h" || final == "l" {
                applyPrivateModes(body.dropFirst(), set: final == "h")
            }
            return
        }
        // Another private marker or an intermediate character makes a sequence this screen leaves alone.
        guard !body.contains(where: { "<=>?".contains($0) || ($0.asciiValue ?? 0) < 0x30 }) else { return }
        if final == "m" {
            applyGraphicRendition(body)
            return
        }
        let numbers = body.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
        let first = numbers.first ?? 0
        let count = max(first, 1)
        switch final {
        case "A":
            moveCursor(row: cursor.row - count, column: cursor.column)
        case "B", "e":
            moveCursor(row: cursor.row + count, column: cursor.column)
        case "C", "a":
            moveCursor(row: cursor.row, column: cursor.column + count)
        case "D":
            moveCursor(row: cursor.row, column: cursor.column - count)
        case "E":
            moveCursor(row: cursor.row + count, column: 0)
        case "F":
            moveCursor(row: cursor.row - count, column: 0)
        case "G", "\u{60}":
            moveCursor(row: cursor.row, column: count - 1)
        case "d":
            moveCursor(row: count - 1, column: cursor.column)
        case "H", "f":
            let column = numbers.count > 1 ? max(numbers[1], 1) : 1
            moveCursor(row: count - 1, column: column - 1)
        case "J":
            eraseDisplay(first)
        case "K":
            eraseLine(first)
        case "P":
            deleteCharacters(count)
        case "@":
            insertBlanks(count)
        case "X":
            erase(row: cursor.row, cursor.column..<(cursor.column + count))
        case "L":
            insertLines(count)
        case "M":
            deleteLines(count)
        case "S":
            scrollUp(count)
        case "T":
            scrollDown(count)
        case "r":
            setScrollRegion(top: first, bottom: numbers.count > 1 ? numbers[1] : 0)
        case "s":
            saveCursor()
        case "u":
            restoreCursor()
        default:
            // Tab stops, reports and the rest leave the screen as it is.
            break
        }
    }

    // MARK: - Modes

    private mutating func applyPrivateModes(_ body: Substring, set: Bool) {
        for mode in body.split(separator: ";").compactMap({ Int($0) }) {
            switch mode {
            case 25:
                cursorVisible = set
            case 1049:
                if set {
                    saveCursor()
                    enterAlternateScreen()
                } else {
                    leaveAlternateScreen()
                    restoreCursor()
                }
            case 47, 1047:
                if set {
                    enterAlternateScreen()
                } else {
                    leaveAlternateScreen()
                }
            case 1048:
                if set {
                    saveCursor()
                } else {
                    restoreCursor()
                }
            case 1000:
                mouseTrackingMode = set ? .x10 : .none
            case 1002:
                mouseTrackingMode = set ? .buttonEvent : .none
            case 1003:
                mouseTrackingMode = set ? .anyEvent : .none
            case 1006:
                sgrMouseMode = set
            default:
                break
            }
        }
    }

    /// A mouse event in the SGR form (DECSET 1006): the button code, then the 1-based column and row, ended by M for a
    /// press or m for a release.
    public static func encodeSGRMouse(button: Int, col: Int, row: Int, pressed: Bool) -> String {
        "\u{1B}[<\(button);\(max(1, col));\(max(1, row))\(pressed ? "M" : "m")"
    }

    private mutating func enterAlternateScreen() {
        if mainBuffer == nil {
            mainBuffer = Buffer(
                screen: screen,
                cursor: cursor,
                savedCursor: savedCursor,
                savedStyle: savedStyle,
                wrapPending: wrapPending,
                scrollTop: scrollTop,
                scrollBottom: scrollBottom
            )
        }
        // The alternate screen starts blank, with the cursor where it was.
        screen = Array(repeating: Row(), count: cursor.row + 1)
        scrollTop = 0
        scrollBottom = rows - 1
        wrapPending = false
    }

    private mutating func leaveAlternateScreen() {
        guard let main = mainBuffer else { return }
        mainBuffer = nil
        screen = main.screen
        cursor = Self.clamp(main.cursor, columns: columns, rows: rows)
        savedCursor = main.savedCursor
        savedStyle = main.savedStyle
        wrapPending = main.wrapPending
        scrollTop = main.scrollTop
        scrollBottom = main.scrollBottom
        while screen.count <= cursor.row {
            screen.append(Row())
        }
    }

    private mutating func saveCursor() {
        savedCursor = cursor
        savedStyle = style
    }

    private mutating func restoreCursor() {
        moveCursor(row: savedCursor.row, column: savedCursor.column)
        style = savedStyle
    }

    // MARK: - Colors and attributes

    private mutating func applyGraphicRendition(_ body: String) {
        guard !body.isEmpty else {
            style = .default
            return
        }
        let parameters = body.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        var index = 0
        while index < parameters.count {
            let parameter = parameters[index]
            if parameter.contains(":") {
                // ITU T.416 form: 38:5:n, 38:2::r:g:b or 38:2:r:g:b, and 4:x underline styles.
                let sub = parameter.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
                let kind = sub.first ?? nil
                if kind == 38 || kind == 48 {
                    if let color = Self.extendedColor(sub.dropFirst().map { $0 ?? 0 }, colonForm: true) {
                        if kind == 38 { style.fg = color } else { style.bg = color }
                    }
                } else if kind == 4 {
                    style.underline = (sub.count > 1 ? (sub[1] ?? 1) : 1) != 0
                }
                index += 1
                continue
            }
            let code = Int(parameter) ?? 0
            switch code {
            case 0:
                style = .default
            case 1:
                style.bold = true
            case 2:
                style.dim = true
            case 3:
                style.italic = true
            case 4:
                style.underline = true
            case 7:
                style.inverse = true
            case 22:
                style.bold = false
                style.dim = false
            case 23:
                style.italic = false
            case 24:
                style.underline = false
            case 27:
                style.inverse = false
            case 30...37:
                style.fg = .standard(UInt8(code - 30))
            case 39:
                style.fg = .default
            case 40...47:
                style.bg = .standard(UInt8(code - 40))
            case 49:
                style.bg = .default
            case 90...97:
                style.fg = .bright(UInt8(code - 90))
            case 100...107:
                style.bg = .bright(UInt8(code - 100))
            case 38, 48, 58:
                let rest = parameters[(index + 1)...].map { Int($0) ?? 0 }
                let consumed: Int
                switch rest.first {
                case 5:
                    consumed = min(rest.count, 2)
                case 2:
                    consumed = min(rest.count, 4)
                default:
                    consumed = min(rest.count, 1)
                }
                if let color = Self.extendedColor(Array(rest.prefix(consumed)), colonForm: false) {
                    if code == 38 { style.fg = color } else if code == 48 { style.bg = color }
                }
                index += consumed
            default:
                break
            }
            index += 1
        }
    }

    /// A 256-color or true color from the parameters after 38 or 48: 5;n or 2;r;g;b.
    private static func extendedColor(_ values: [Int], colonForm: Bool) -> TerminalColor? {
        guard let mode = values.first else { return nil }
        func byte(_ value: Int) -> UInt8 { UInt8(min(max(value, 0), 255)) }
        switch mode {
        case 5:
            guard values.count >= 2 else { return nil }
            return .palette256(byte(values[1]))
        case 2:
            // The colon form may carry a color space id before the components.
            let components = colonForm && values.count >= 5 ? Array(values.suffix(3)) : Array(values.dropFirst().prefix(3))
            guard components.count == 3 else { return nil }
            return .rgb(byte(components[0]), byte(components[1]), byte(components[2]))
        default:
            return nil
        }
    }

    // MARK: - Cursor and scrolling

    private mutating func moveCursor(row: Int, column: Int) {
        cursor.row = min(max(row, 0), rows - 1)
        cursor.column = min(max(column, 0), columns - 1)
        wrapPending = false
        ensureRows(through: cursor.row)
    }

    private mutating func ensureRows(through row: Int) {
        while screen.count <= row {
            screen.append(Row())
        }
    }

    private mutating func lineFeed() {
        wrapPending = false
        if cursor.row == scrollBottom {
            scrollUp(1)
            return
        }
        if cursor.row < rows - 1 {
            cursor.row += 1
            ensureRows(through: cursor.row)
        }
    }

    private mutating func reverseIndex() {
        wrapPending = false
        if cursor.row == scrollTop {
            scrollDown(1)
        } else {
            moveCursor(row: cursor.row - 1, column: cursor.column)
        }
    }

    /// Moves the scroll region's rows up. The top row of a region starting at the main screen's top goes to the
    /// scrolled-off lines; others are gone.
    private mutating func scrollUp(_ count: Int) {
        ensureRows(through: scrollBottom)
        for _ in 0..<min(count, scrollBottom - scrollTop + 1) {
            let top = screen.remove(at: scrollTop)
            if scrollTop == 0, !isAlternateScreen {
                pushScrollback(top, continued: screen.first?.continuesLine ?? false)
            }
            screen.insert(Row(), at: scrollBottom)
        }
    }

    private mutating func scrollDown(_ count: Int) {
        ensureRows(through: scrollBottom)
        for _ in 0..<min(count, scrollBottom - scrollTop + 1) {
            screen.remove(at: scrollBottom)
            screen.insert(Row(), at: scrollTop)
        }
    }

    private mutating func setScrollRegion(top: Int, bottom: Int) {
        let upper = top > 0 ? top - 1 : 0
        let lower = bottom > 0 ? min(bottom, rows) - 1 : rows - 1
        guard upper < lower else { return }
        scrollTop = upper
        scrollBottom = lower
        moveCursor(row: 0, column: 0)
    }

    private mutating func insertLines(_ count: Int) {
        guard cursor.row >= scrollTop, cursor.row <= scrollBottom else { return }
        ensureRows(through: scrollBottom)
        for _ in 0..<min(count, scrollBottom - cursor.row + 1) {
            screen.remove(at: scrollBottom)
            screen.insert(Row(), at: cursor.row)
        }
        cursor.column = 0
        wrapPending = false
    }

    private mutating func deleteLines(_ count: Int) {
        guard cursor.row >= scrollTop, cursor.row <= scrollBottom else { return }
        ensureRows(through: scrollBottom)
        for _ in 0..<min(count, scrollBottom - cursor.row + 1) {
            screen.remove(at: cursor.row)
            screen.insert(Row(), at: scrollBottom)
        }
        cursor.column = 0
        wrapPending = false
    }

    private mutating func pushScrollback(_ row: Row, continued: Bool) {
        if hasScrollback && !row.continuesLine {
            scrollback += "\n"
        }
        scrollback += Self.text(of: row, continued: continued)
        hasScrollback = true
        trimScrollback()
        styledScrollback.append(row)
        if styledScrollback.count > Self.styledScrollbackLimit + Self.styledScrollbackLimit / 4 {
            styledScrollback.removeFirst(styledScrollback.count - Self.styledScrollbackLimit)
        }
    }

    private mutating func trimScrollback() {
        let utf8 = scrollback.utf8
        guard utf8.count > Self.scrollbackLimit else { return }
        let cut = utf8.index(utf8.endIndex, offsetBy: -(Self.scrollbackLimit * 3 / 4))
        let from = utf8[cut...].firstIndex(of: UInt8(ascii: "\n")).map { utf8.index(after: $0) } ?? cut
        scrollback = String(decoding: utf8[from...], as: UTF8.self)
    }

    // MARK: - Erasing and editing

    private mutating func eraseDisplay(_ mode: Int) {
        switch mode {
        case 0:
            eraseLine(0)
            screen.removeSubrange((cursor.row + 1)...)
        case 1:
            eraseLine(1)
            for row in 0..<cursor.row {
                screen[row] = Row()
            }
        case 2:
            screen = Array(repeating: Row(), count: cursor.row + 1)
        case 3:
            scrollback = ""
            hasScrollback = false
            styledScrollback = []
        default:
            break
        }
    }

    private mutating func eraseLine(_ mode: Int) {
        switch mode {
        case 0:
            erase(row: cursor.row, cursor.column..<columns)
        case 1:
            erase(row: cursor.row, 0..<(cursor.column + 1))
        case 2:
            erase(row: cursor.row, 0..<columns)
        default:
            break
        }
    }

    /// Blanks cells on a row. With a background color set, the blanks take it, the way terminals erase; otherwise
    /// blanks that reach the end of the row's text are dropped.
    private mutating func erase(row: Int, _ range: Range<Int>) {
        if style.bg != .default {
            let upper = min(range.upperBound, columns)
            let lower = min(range.lowerBound, upper)
            guard lower < upper else { return }
            if screen[row].cells.count < upper {
                screen[row].cells.append(contentsOf: repeatElement(Self.blank, count: upper - screen[row].cells.count))
            }
            breakWideCharacters(row: row, lower..<upper)
            let filled = Cell(character: " ", style: TerminalCellStyle(bg: style.bg))
            screen[row].cells.replaceSubrange(lower..<upper, with: repeatElement(filled, count: upper - lower))
            return
        }
        let count = screen[row].cells.count
        let lower = min(range.lowerBound, count)
        let upper = min(range.upperBound, count)
        guard lower < upper else { return }
        breakWideCharacters(row: row, lower..<upper)
        if upper == count {
            screen[row].cells.removeSubrange(lower...)
        } else {
            screen[row].cells.replaceSubrange(lower..<upper, with: repeatElement(Self.blank, count: upper - lower))
        }
    }

    private mutating func deleteCharacters(_ count: Int) {
        let start = cursor.column
        guard start < screen[cursor.row].cells.count else { return }
        let end = min(start + count, screen[cursor.row].cells.count)
        breakWideCharacters(row: cursor.row, start..<end)
        screen[cursor.row].cells.removeSubrange(start..<end)
    }

    private mutating func insertBlanks(_ count: Int) {
        let start = cursor.column
        guard start < screen[cursor.row].cells.count else { return }
        breakWideCharacters(row: cursor.row, start..<start)
        screen[cursor.row].cells.insert(contentsOf: repeatElement(Self.blank, count: count), at: start)
        if screen[cursor.row].cells.count > columns {
            screen[cursor.row].cells.removeSubrange(columns...)
            // A wide character pushed half past the last column is gone.
            if Self.width(of: screen[cursor.row].cells[columns - 1].character) == 2 {
                screen[cursor.row].cells[columns - 1] = Self.blank
            }
        }
    }

    /// A wide character that a change to the cells in range cuts in half leaves a blank in its other half.
    private mutating func breakWideCharacters(row: Int, _ range: Range<Int>) {
        let count = screen[row].cells.count
        if range.lowerBound > 0, range.lowerBound < count, screen[row].cells[range.lowerBound].character == Self.wideTail {
            screen[row].cells[range.lowerBound - 1] = Self.blank
        }
        if range.upperBound < count, screen[row].cells[range.upperBound].character == Self.wideTail {
            screen[row].cells[range.upperBound] = Self.blank
        }
    }

    private func rowText(at index: Int) -> String {
        Self.text(of: screen[index], continued: index + 1 < screen.count && screen[index + 1].continuesLine)
    }

    /// A row's text. Trailing blanks are dropped unless the line continues on the next row.
    private static func text(of row: Row, continued: Bool) -> String {
        var line = String(row.cells.lazy.map(\.character).filter { $0 != wideTail })
        if !continued {
            while line.last == " " {
                line.removeLast()
            }
        }
        return line
    }
}

// MARK: - Search and links

extension TerminalScreen {
    /// Searches precomputed styled lines without re-running `styledLines()`.
    public static func search(in lines: [TerminalStyledLine], query: String, caseSensitive: Bool = false) -> [TerminalSearchMatch] {
        guard !query.isEmpty else { return [] }
        let options: NSString.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        var matches: [TerminalSearchMatch] = []
        for (lineIndex, line) in lines.enumerated() {
            let plain = line.text
            guard !plain.isEmpty else { continue }
            let text = plain as NSString
            var searchStart = 0
            while searchStart < text.length {
                let found = text.range(of: query, options: options, range: NSRange(location: searchStart, length: text.length - searchStart))
                guard found.location != NSNotFound, found.length > 0 else { break }
                matches.append(TerminalSearchMatch(lineIndex: lineIndex, utf16Location: found.location, utf16Length: found.length))
                searchStart = found.location + found.length
            }
        }
        return matches
    }

    /// Detects hyperlinks, URLs, and file paths on precomputed styled lines without re-running `styledLines()`.
    public static func detectLinks(in lines: [TerminalStyledLine]) -> [TerminalLinkMatch] {
        var links: [TerminalLinkMatch] = []
        for (lineIndex, line) in lines.enumerated() {
            var lineLinks = hyperlinkMatches(in: line, lineIndex: lineIndex)
            let plain = line.text
            guard !plain.isEmpty else {
                if !lineLinks.isEmpty {
                    links += lineLinks
                }
                continue
            }
            var textLinks: [TerminalLinkMatch] = []
            if plain.utf8.contains(0x3A) && plain.contains("://") {
                textLinks += urlMatches(in: plain, lineIndex: lineIndex)
            }
            if plain.utf8.contains(0x2E) {
                textLinks += filePathMatches(in: plain, lineIndex: lineIndex)
            }
            if !textLinks.isEmpty {
                for candidate in textLinks where !lineLinks.contains(where: { $0.overlaps(candidate) }) {
                    lineLinks.append(candidate)
                }
            }
            if lineLinks.count > 1 {
                links += lineLinks.sorted { $0.utf16Location < $1.utf16Location }
            } else if !lineLinks.isEmpty {
                links += lineLinks
            }
        }
        return links
    }

    /// Where the query appears on the lines of `styledLines()`, scrollback included, top to bottom. Matches on a line
    /// do not overlap.
    public func search(query: String, caseSensitive: Bool = false) -> [TerminalSearchMatch] {
        Self.search(in: styledLines(), query: query, caseSensitive: caseSensitive)
    }

    /// The links on the lines of `styledLines()`, top to bottom and left to right: OSC 8 hyperlinks first, then web
    /// addresses and file paths in the text outside them. A file path counts when it has a folder or a line number,
    /// such as `src/app.ts:12` or `main.swift:3:5`.
    public func detectLinks() -> [TerminalLinkMatch] {
        Self.detectLinks(in: styledLines())
    }

    /// http and https addresses up to the first space, quote or angle bracket.
    private static let urlPattern = try! NSRegularExpression(pattern: #"https?://[^\s<>"'\x60]+"#)

    /// A relative or absolute path whose last part has an extension, then an optional `:line` and `:column`.
    private static let filePathPattern = try! NSRegularExpression(
        pattern: #"(?<![\w./~-])((?:~|\.{1,2})?/?(?:[\w.-]+/)*[\w-][\w.-]*\.[A-Za-z][A-Za-z0-9]{0,9})(?::(\d+))?(?::\d+)?(?![\w/])"#
    )

    /// Neighboring spans with the same OSC 8 hyperlink make one link, whatever their styles.
    private static func hyperlinkMatches(in line: TerminalStyledLine, lineIndex: Int) -> [TerminalLinkMatch] {
        var matches: [TerminalLinkMatch] = []
        var location = 0
        for span in line.spans {
            let length = span.text.utf16.count
            defer { location += length }
            guard let target = span.hyperlink else { continue }
            if let last = matches.last, last.target == target, last.utf16Location + last.utf16Length == location {
                matches[matches.count - 1] = TerminalLinkMatch(
                    lineIndex: lineIndex,
                    utf16Location: last.utf16Location,
                    utf16Length: last.utf16Length + length,
                    target: target,
                    kind: last.kind
                )
            } else {
                let kind: TerminalLinkKind = URL(string: target).map { $0.isFileURL ? .filePath(path: $0.path, line: nil) : .url } ?? .url
                matches.append(TerminalLinkMatch(lineIndex: lineIndex, utf16Location: location, utf16Length: length, target: target, kind: kind))
            }
        }
        return matches
    }

    private static func urlMatches(in text: String, lineIndex: Int) -> [TerminalLinkMatch] {
        let nsText = text as NSString
        return urlPattern.matches(in: text, range: NSRange(location: 0, length: nsText.length)).map { match in
            let target = trimmedURL(nsText.substring(with: match.range))
            return TerminalLinkMatch(
                lineIndex: lineIndex,
                utf16Location: match.range.location,
                utf16Length: target.utf16.count,
                target: target,
                kind: .url
            )
        }
    }

    /// An address in a sentence often ends with the sentence's punctuation or a closing bracket that opened before it.
    private static func trimmedURL(_ raw: String) -> String {
        let openers: [Character: Character] = [")": "(", "]": "[", "}": "{"]
        var url = Substring(raw)
        while let last = url.last {
            if ".,;:!?'\"".contains(last) {
                url.removeLast()
            } else if let opener = openers[last], url.filter({ $0 == opener }).count < url.filter({ $0 == last }).count {
                url.removeLast()
            } else {
                break
            }
        }
        return String(url)
    }

    private static func filePathMatches(in text: String, lineIndex: Int) -> [TerminalLinkMatch] {
        let nsText = text as NSString
        return filePathPattern.matches(in: text, range: NSRange(location: 0, length: nsText.length)).compactMap { match in
            let path = nsText.substring(with: match.range(at: 1))
            let lineRange = match.range(at: 2)
            let line = lineRange.location == NSNotFound ? nil : Int(nsText.substring(with: lineRange))
            // A bare name such as e.g or example.com is prose, not a file.
            guard path.contains("/") || line != nil else { return nil }
            return TerminalLinkMatch(
                lineIndex: lineIndex,
                utf16Location: match.range.location,
                utf16Length: match.range.length,
                target: path,
                kind: .filePath(path: path, line: line)
            )
        }
    }
}
