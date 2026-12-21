import SwiftUI
import MorphCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

#if os(macOS)
typealias MorphTerminalPlatformColor = NSColor
typealias MorphTerminalPlatformFont = NSFont
#else
typealias MorphTerminalPlatformColor = UIColor
typealias MorphTerminalPlatformFont = UIFont
#endif

// MARK: - Palette

/// Muted ANSI palette for Morph's terminal. The sixteen base colors follow the Anymorph syntax palette for light and
/// dark appearances, so `ls --color`, git and test runners stay readable without neon hues. The 256-color cube and
/// true colors are drawn as the program asks.
@MainActor
enum MorphTerminalPalette {
    private static let darkBase16: [UInt32] = [
        0x3A3A3A, 0xE06C75, 0x98C379, 0xE5C07B, 0x83A598, 0xD3869B, 0x7EC8C1, 0xD4D4D4,
        0x6B6B6B, 0xF28B94, 0xB5E08F, 0xF0D28F, 0xA3C4B8, 0xE3A5B7, 0x9EDCD5, 0xFAFAFA,
    ]
    private static let lightBase16: [UInt32] = [
        0x161616, 0xB42318, 0x2F7A4D, 0x9A6700, 0x2B6CB0, 0x8F3F71, 0x0F766E, 0x8C8C8C,
        0x5C5C5C, 0xD92D20, 0x3E9A62, 0xB45309, 0x3B82C4, 0xA84D88, 0x14968B, 0xB8B8B8,
    ]

    static let defaultForeground = dynamic(lightHex: 0x161616, darkHex: 0xFAFAFA)
    static let defaultBackground = dynamic(lightHex: 0xFFFFFF, darkHex: 0x000000)
    static let unfocusedCursor = dynamic(lightHex: 0x161616, lightAlpha: 0.28, darkHex: 0xFAFAFA, darkAlpha: 0.32)
    static let markedTextBackground = dynamic(lightHex: 0xA4A4A4, lightAlpha: 0.22, darkHex: 0xA4A4A4, darkAlpha: 0.22)
    #if os(macOS)
    static let selectionBackground: MorphTerminalPlatformColor = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if isDark {
            return hexColor(
                MorphTextSelectionStyle.dark.terminalBackground.hex,
                alpha: CGFloat(MorphTextSelectionStyle.dark.terminalBackground.alpha)
            )
        }
        var resolved = AnymorphColor.nsTextSelectionBackground
        appearance.performAsCurrentDrawingAppearance {
            if let srgb = AnymorphColor.nsTextSelectionBackground.usingColorSpace(.sRGB) {
                resolved = srgb
            }
        }
        return resolved
    }
    #else
    static let selectionBackground = dynamic(
        lightHex: MorphTextSelectionStyle.light.terminalBackground.hex,
        lightAlpha: CGFloat(MorphTextSelectionStyle.light.terminalBackground.alpha),
        darkHex: MorphTextSelectionStyle.dark.terminalBackground.hex,
        darkAlpha: CGFloat(MorphTextSelectionStyle.dark.terminalBackground.alpha)
    )
    #endif

    private static let base16: [MorphTerminalPlatformColor] = (0..<16).map { index in
        dynamic(lightHex: lightBase16[index], darkHex: darkBase16[index])
    }

    private static let extended: [MorphTerminalPlatformColor] = (16..<256).map { index in
        let rgb = TerminalColor.xtermRGB(paletteIndex: index)
        return rgbColor(rgb.red, rgb.green, rgb.blue)
    }

    static func dynamic(lightHex: UInt32, lightAlpha: CGFloat = 1, darkHex: UInt32, darkAlpha: CGFloat = 1) -> MorphTerminalPlatformColor {
        #if os(macOS)
        return NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return hexColor(isDark ? darkHex : lightHex, alpha: isDark ? darkAlpha : lightAlpha)
        }
        #else
        return UIColor { trait in
            let isDark = trait.userInterfaceStyle == .dark
            return hexColor(isDark ? darkHex : lightHex, alpha: isDark ? darkAlpha : lightAlpha)
        }
        #endif
    }

    private nonisolated static func hexColor(_ hex: UInt32, alpha: CGFloat) -> MorphTerminalPlatformColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255
        let g = CGFloat((hex >> 8) & 0xFF) / 255
        let b = CGFloat(hex & 0xFF) / 255
        #if os(macOS)
        return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
        #else
        return UIColor(red: r, green: g, blue: b, alpha: alpha)
        #endif
    }

    private static func rgbColor(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> MorphTerminalPlatformColor {
        hexColor(UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b), alpha: 1)
    }

    /// The color to draw, or nil for the terminal's default color.
    static func color(_ color: TerminalColor) -> MorphTerminalPlatformColor? {
        switch color {
        case .default:
            return nil
        case let .rgb(r, g, b):
            return rgbColor(r, g, b)
        default:
            guard let index = color.paletteIndex else { return nil }
            return index < 16 ? base16[index] : extended[index - 16]
        }
    }

    /// Foreground and background for a cell style, with inverse and dim applied.
    static func resolve(_ style: TerminalCellStyle, isCursor: Bool, focused: Bool) -> (fg: MorphTerminalPlatformColor, bg: MorphTerminalPlatformColor?) {
        var fg = color(style.fg) ?? defaultForeground
        var bg = color(style.bg)
        if style.inverse {
            let swappedBg = fg
            fg = bg ?? defaultBackground
            bg = swappedBg
        }
        if style.dim {
            fg = fg.withAlphaComponent(0.6)
        }
        if isCursor {
            if focused {
                let cursorBg = fg
                fg = bg ?? defaultBackground
                bg = cursorBg
            } else {
                bg = unfocusedCursor
            }
        }
        return (fg, bg)
    }
}

// MARK: - Line Layout

/// A run to draw: a span of a terminal line, or the cell under the cursor.
struct MorphTerminalSegment: Equatable {
    var text: String
    var style: TerminalCellStyle
    var isCursor: Bool
}

enum MorphTerminalLayout {
    /// How many cells a character takes: two for Hangul, CJK and emoji, one otherwise.
    static func cellWidth(_ character: Character) -> Int {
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

    /// Splits a line into segments, with the character at `cursorCell` as its own cursor segment. A cursor past the
    /// end of the line is drawn on a blank padded out to its column.
    static func segments(for line: TerminalStyledLine, cursorCell: Int?) -> [MorphTerminalSegment] {
        guard let cursorCell, cursorCell >= 0 else {
            return line.spans.map { MorphTerminalSegment(text: $0.text, style: $0.style, isCursor: false) }
        }
        var out: [MorphTerminalSegment] = []
        out.reserveCapacity(line.spans.count + 2)
        var cell = 0
        var placed = false
        for span in line.spans {
            if placed {
                out.append(MorphTerminalSegment(text: span.text, style: span.style, isCursor: false))
                continue
            }
            let spanCells = span.text.reduce(0) { $0 + cellWidth($1) }
            if cursorCell >= cell + spanCells {
                out.append(MorphTerminalSegment(text: span.text, style: span.style, isCursor: false))
                cell += spanCells
                continue
            }
            var before = ""
            var after = ""
            var cursorChar: Character = " "
            var found = false
            var c = cell
            for ch in span.text {
                if found {
                    after.append(ch)
                    continue
                }
                let w = cellWidth(ch)
                if cursorCell < c + w {
                    cursorChar = ch
                    found = true
                } else {
                    before.append(ch)
                }
                c += w
            }
            if !before.isEmpty { out.append(MorphTerminalSegment(text: before, style: span.style, isCursor: false)) }
            out.append(MorphTerminalSegment(text: String(cursorChar), style: span.style, isCursor: true))
            if !after.isEmpty { out.append(MorphTerminalSegment(text: after, style: span.style, isCursor: false)) }
            placed = true
        }
        if !placed {
            let pad = cursorCell - cell
            if pad > 0 {
                out.append(MorphTerminalSegment(text: String(repeating: " ", count: pad), style: .default, isCursor: false))
            }
            out.append(MorphTerminalSegment(text: " ", style: .default, isCursor: true))
        }
        return out
    }

    /// The lines to draw: the styled snapshot, or the plain output split into lines when no styled rows exist yet.
    static func displayLines(_ lines: [TerminalStyledLine], fallbackText: String) -> [TerminalStyledLine] {
        if !lines.isEmpty || fallbackText.isEmpty { return lines }
        return fallbackText.split(separator: "\n", omittingEmptySubsequences: false).map {
            TerminalStyledLine(spans: [TerminalStyledSpan(text: String($0), style: .default)], isScrollback: false)
        }
    }

    /// The index in `lines` of the row the cursor is on.
    static func cursorLineIndex(lines: [TerminalStyledLine], cursor: CodeTerminalCursorState?) -> Int? {
        guard let cursor, cursor.visible else { return nil }
        let scrollback = cursor.isAlternateScreen ? 0 : (lines.firstIndex(where: { !$0.isScrollback }) ?? lines.count)
        return scrollback + cursor.row
    }
}

/// Sends keystrokes to the PTY one batch at a time, in the order they were typed.
@MainActor
final class MorphTerminalInputQueue {
    private struct Pending {
        let sessionKey: String
        let projectId: String
        var data: String
    }

    private var pending: [Pending] = []
    private var isDraining = false

    func enqueue(_ data: String, sessionKey: String, projectId: String, send: @escaping @MainActor (String, String, String) async -> Void) {
        guard !data.isEmpty else { return }
        if var last = pending.last, last.sessionKey == sessionKey, last.projectId == projectId {
            last.data += data
            pending[pending.count - 1] = last
        } else {
            pending.append(Pending(sessionKey: sessionKey, projectId: projectId, data: data))
        }
        guard !isDraining else { return }
        isDraining = true
        Task { @MainActor in
            while !pending.isEmpty {
                let next = pending.removeFirst()
                await send(next.sessionKey, next.projectId, next.data)
            }
            isDraining = false
        }
    }
}

// MARK: - Public View

/// Live interactive terminal for one PTY session: ANSI colors and attributes, the cursor, typing straight into the
/// shell, selection and copy, and the grid size reported back to the PTY as the pane resizes.
public struct MorphTerminalView: View {
    @Bindable var state: MorphAppState
    let sessionKey: String
    let projectId: String
    let searchMatches: [TerminalSearchMatch]
    let activeSearchMatchIndex: Int
    let links: [TerminalLinkMatch]
    let mouseTrackingMode: TerminalMouseMode
    let sgrMouseMode: Bool
    let onOpenURL: ((URL) -> Void)?
    let onOpenFileLink: ((String, Int?) -> Void)?
    let onFindShortcut: (() -> Void)?
    @State private var inputQueue = MorphTerminalInputQueue()

    public init(
        state: MorphAppState,
        sessionKey: String,
        projectId: String,
        searchMatches: [TerminalSearchMatch] = [],
        activeSearchMatchIndex: Int = 0,
        links: [TerminalLinkMatch] = [],
        mouseTrackingMode: TerminalMouseMode = .none,
        sgrMouseMode: Bool = false,
        onOpenURL: ((URL) -> Void)? = nil,
        onOpenFileLink: ((String, Int?) -> Void)? = nil,
        onFindShortcut: (() -> Void)? = nil
    ) {
        self.state = state
        self.sessionKey = sessionKey
        self.projectId = projectId
        self.searchMatches = searchMatches
        self.activeSearchMatchIndex = activeSearchMatchIndex
        self.links = links
        self.mouseTrackingMode = mouseTrackingMode
        self.sgrMouseMode = sgrMouseMode
        self.onOpenURL = onOpenURL
        self.onOpenFileLink = onOpenFileLink
        self.onFindShortcut = onFindShortcut
    }

    public var body: some View {
        let key = sessionKey
        let pid = projectId
        MorphTerminalSurface(
            lines: state.codeTerminalStyledLines[key] ?? [],
            fallbackText: state.codeTerminalOutputs[key] ?? "",
            revision: state.codeTerminalRevisionByKey[key] ?? 0,
            cursor: state.codeTerminalCursorByKey[key],
            isRunning: state.codeTerminalSessions[key]?.running == true,
            decorations: MorphTerminalDecorations(
                searchMatches: searchMatches,
                activeSearchMatchIndex: activeSearchMatchIndex,
                links: links
            ),
            mouseTrackingMode: mouseTrackingMode,
            sgrMouseMode: sgrMouseMode,
            onOpenLink: { link in openLink(link) },
            onFindShortcut: onFindShortcut,
            onInput: { data in
                guard !pid.isEmpty else { return }
                inputQueue.enqueue(data, sessionKey: key, projectId: pid) { k, p, d in
                    await state.sendCodeTerminalInput(sessionKey: k, projectId: p, data: d)
                }
            },
            onResize: { cols, rows in
                guard !pid.isEmpty else { return }
                Task { await state.resizeCodeTerminalSession(sessionKey: key, projectId: pid, cols: cols, rows: rows) }
            },
            onClear: {
                guard !pid.isEmpty else { return }
                state.clearCodeTerminalOutput(sessionKey: key)
                // Ask the shell to redraw its prompt on the cleared screen.
                inputQueue.enqueue("\u{0C}", sessionKey: key, projectId: pid) { k, p, d in
                    await state.sendCodeTerminalInput(sessionKey: k, projectId: p, data: d)
                }
            }
        )
        .id(key)
    }

    private func openLink(_ link: TerminalLinkMatch) {
        switch link.kind {
        case .url:
            if let url = URL(string: link.target) { onOpenURL?(url) }
        case let .filePath(path, line):
            onOpenFileLink?(path, line)
        }
    }
}

/// Search matches and links drawn over the terminal text, with ranges on the lines of the styled snapshot.
struct MorphTerminalDecorations: Equatable {
    var searchMatches: [TerminalSearchMatch] = []
    var activeSearchMatchIndex: Int = 0
    var links: [TerminalLinkMatch] = []

    /// Pre-indexed lookups keyed by `lineIndex` so touch line rendering runs in O(1) instead of O(M + K).
    let matchesByLine: [Int: [(match: TerminalSearchMatch, isActive: Bool)]]
    let linksByLine: [Int: [(index: Int, link: TerminalLinkMatch)]]

    static let none = MorphTerminalDecorations()

    init(
        searchMatches: [TerminalSearchMatch] = [],
        activeSearchMatchIndex: Int = 0,
        links: [TerminalLinkMatch] = []
    ) {
        self.searchMatches = searchMatches
        self.activeSearchMatchIndex = activeSearchMatchIndex
        self.links = links
        if searchMatches.isEmpty {
            self.matchesByLine = [:]
        } else {
            var map: [Int: [(match: TerminalSearchMatch, isActive: Bool)]] = [:]
            for (index, match) in searchMatches.enumerated() {
                map[match.lineIndex, default: []].append((match, index == activeSearchMatchIndex))
            }
            self.matchesByLine = map
        }
        if links.isEmpty {
            self.linksByLine = [:]
        } else {
            var map: [Int: [(index: Int, link: TerminalLinkMatch)]] = [:]
            for (index, link) in links.enumerated() {
                map[link.lineIndex, default: []].append((index, link))
            }
            self.linksByLine = map
        }
    }

    static func == (lhs: MorphTerminalDecorations, rhs: MorphTerminalDecorations) -> Bool {
        lhs.searchMatches == rhs.searchMatches
            && lhs.activeSearchMatchIndex == rhs.activeSearchMatchIndex
            && lhs.links == rhs.links
    }

    var activeMatch: TerminalSearchMatch? {
        searchMatches.indices.contains(activeSearchMatchIndex) ? searchMatches[activeSearchMatchIndex] : nil
    }

    /// Matches and links on one line, for the touch terminal that draws line by line.
    func matches(onLine lineIndex: Int) -> [(match: TerminalSearchMatch, isActive: Bool)] {
        matchesByLine[lineIndex] ?? []
    }

    func indexedLinks(onLine lineIndex: Int) -> [(index: Int, link: TerminalLinkMatch)] {
        linksByLine[lineIndex] ?? []
    }

    func links(onLine lineIndex: Int) -> [TerminalLinkMatch] {
        (linksByLine[lineIndex] ?? []).map(\.link)
    }
}

/// Colors for search matches, in Morph's one tone: every match on a gray wash, the current one in inverse ink.
@MainActor
enum MorphTerminalHighlight {
    static let match = MorphTerminalPalette.dynamic(lightHex: 0xA4A4A4, lightAlpha: 0.35, darkHex: 0xA4A4A4, darkAlpha: 0.35)
    static let activeMatch = MorphTerminalPalette.dynamic(lightHex: 0x161616, darkHex: 0xFAFAFA)
    static let activeMatchForeground = MorphTerminalPalette.dynamic(lightHex: 0xFAFAFA, darkHex: 0x161616)
}

/// The terminal surface without app state, for one snapshot of lines and cursor.
struct MorphTerminalSurface: View {
    let lines: [TerminalStyledLine]
    let fallbackText: String
    var revision: Int = 0
    let cursor: CodeTerminalCursorState?
    let isRunning: Bool
    var decorations: MorphTerminalDecorations = .none
    var mouseTrackingMode: TerminalMouseMode = .none
    var sgrMouseMode: Bool = false
    var onOpenLink: (@MainActor (TerminalLinkMatch) -> Void)? = nil
    var onFindShortcut: (() -> Void)? = nil
    let onInput: @MainActor (String) -> Void
    let onResize: @MainActor (Int, Int) -> Void
    let onClear: @MainActor () -> Void

    static let fontSize: CGFloat = 12

    var body: some View {
        let display = MorphTerminalLayout.displayLines(lines, fallbackText: fallbackText)
        ZStack(alignment: .topLeading) {
            #if os(macOS)
            MorphInteractiveTerminalRepresentable(
                lines: display,
                revision: revision,
                cursor: isRunning ? cursor : nil,
                decorations: decorations,
                mouseTrackingMode: isRunning ? mouseTrackingMode : .none,
                sgrMouseMode: sgrMouseMode,
                onOpenLink: onOpenLink,
                onFindShortcut: onFindShortcut,
                onInput: onInput,
                onResize: onResize,
                onClear: onClear
            )
            #else
            MorphTerminalTouchView(
                lines: display,
                revision: revision,
                cursor: isRunning ? cursor : nil,
                isRunning: isRunning,
                decorations: decorations,
                onOpenLink: onOpenLink,
                onInput: onInput,
                onResize: onResize,
                onClear: onClear
            )
            #endif
            if display.isEmpty {
                Text(isRunning ? L("Waiting for shell output…") : L("Preparing interactive terminal…"))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
    }
}

#if os(macOS)

// MARK: - macOS Interactive Terminal

/// Translates a key press into the bytes a PTY expects, or nil for keys the terminal leaves to the app.
enum MorphTerminalKeyTranslator {
    static func bytes(for event: NSEvent) -> String? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) { return nil }
        let option = flags.contains(.option)
        switch event.keyCode {
        case 36, 76: return "\r"
        case 51: return option ? "\u{1B}\u{7F}" : "\u{7F}"
        case 117: return "\u{1B}[3~"
        case 48: return flags.contains(.shift) ? "\u{1B}[Z" : "\t"
        case 53: return "\u{1B}"
        case 126: return "\u{1B}[A"
        case 125: return "\u{1B}[B"
        case 124: return option ? "\u{1B}f" : "\u{1B}[C"
        case 123: return option ? "\u{1B}b" : "\u{1B}[D"
        case 115: return "\u{1B}[H"
        case 119: return "\u{1B}[F"
        case 116: return "\u{1B}[5~"
        case 121: return "\u{1B}[6~"
        default: break
        }
        if flags.contains(.control), let raw = event.charactersIgnoringModifiers?.lowercased(), let scalar = raw.unicodeScalars.first {
            switch scalar.value {
            case 0x61...0x7A: // a-z → 0x01-0x1A
                return String(UnicodeScalar(UInt8(scalar.value - 0x60)))
            case 0x20, 0x40, 0x32: return "\u{00}" // Ctrl+Space, Ctrl+@, Ctrl+2
            case 0x5B: return "\u{1B}"            // Ctrl+[
            case 0x5C: return "\u{1C}"            // Ctrl+\
            case 0x5D: return "\u{1D}"            // Ctrl+]
            case 0x5E, 0x36: return "\u{1E}"      // Ctrl+^
            case 0x5F, 0x2D: return "\u{1F}"      // Ctrl+_
            default: break
            }
        }
        return nil
    }
}

/// Scroll view that reports its size so the terminal grid can follow it.
final class MorphTerminalScrollView: NSScrollView {
    var onSizeChange: (@MainActor () -> Void)?

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { onSizeChange?() }
    }
}

/// Selectable text view that is also the terminal's keyboard: it takes focus on click, sends typed keys, IME text,
/// paste and control keys to the PTY, and keeps ⌘C, ⌘A and ⌘F for selection, copy and find.
final class MorphInteractiveTerminalNSView: NSTextView {
    var onInput: (@MainActor (String) -> Void)?
    var onClear: (@MainActor () -> Void)?
    var onFocusChange: (@MainActor (Bool) -> Void)?
    var onMarkedTextChange: (@MainActor (String) -> Void)?
    var onFindShortcut: (() -> Void)?
    /// Opens the link with this index in the coordinator's link list.
    var onLinkActivate: (@MainActor (Int) -> Void)?
    /// The 1-based grid cell under a point in this view, or nil outside the screen.
    var gridCell: (@MainActor (NSPoint) -> (col: Int, row: Int)?)?
    var mouseTrackingMode: TerminalMouseMode = .none
    var sgrMouseMode = false
    /// Character index of the cursor in the text storage, for placing the IME candidate window.
    var cursorCharacterIndex: Int = 0
    private var markedBuffer = ""
    private var pressedMouseButton: Int?
    private var scrollRemainder: CGFloat = 0
    private let cursorGuard = MorphMacTextViewCursorGuard()

    static let linkIndexKey = NSAttributedString.Key("MorphTerminalLinkIndex")

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocusChange?(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocusChange?(false) }
        return ok
    }

    override func keyDown(with event: NSEvent) {
        if hasMarkedText() {
            interpretKeyEvents([event])
            return
        }
        if let bytes = MorphTerminalKeyTranslator.bytes(for: event) {
            onInput?(bytes)
            return
        }
        if event.modifierFlags.contains(.command) {
            if event.charactersIgnoringModifiers?.lowercased() == "f", let onFindShortcut {
                onFindShortcut()
                return
            }
            super.keyDown(with: event)
            return
        }
        interpretKeyEvents([event])
    }

    // MARK: Links and mouse reporting

    /// The index of the link drawn at a point in window coordinates, if any.
    private func linkIndex(at windowPoint: NSPoint) -> Int? {
        guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else { return nil }
        var point = convert(windowPoint, from: nil)
        point.x -= textContainerOrigin.x
        point.y -= textContainerOrigin.y
        let glyph = layoutManager.glyphIndex(for: point, in: textContainer)
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
        guard glyphRect.contains(point) else { return nil }
        let characterIndex = layoutManager.characterIndexForGlyph(at: glyph)
        guard characterIndex < storage.length else { return nil }
        return storage.attribute(Self.linkIndexKey, at: characterIndex, effectiveRange: nil) as? Int
    }

    /// Whether a full-screen program asked for mouse events; holding Option keeps the click for text selection.
    private func reportsMouse(_ event: NSEvent) -> Bool {
        mouseTrackingMode != .none && !event.modifierFlags.contains(.option)
    }

    private func sendMouse(button: Int, event: NSEvent, pressed: Bool) {
        guard let cell = gridCell?(convert(event.locationInWindow, from: nil)) else { return }
        if sgrMouseMode {
            onInput?(TerminalScreen.encodeSGRMouse(button: button, col: cell.col, row: cell.row, pressed: pressed))
        } else {
            // The X10 form: one byte each for the button, column and row, offset by 32. Releases report button 3.
            let code = pressed ? button : 3 + (button & ~3)
            let bytes = [32 + code, 32 + min(cell.col, 223), 32 + min(cell.row, 223)].compactMap { UnicodeScalar($0) }
            onInput?("\u{1B}[M" + String(String.UnicodeScalarView(bytes)))
        }
    }

    private static func modifierBits(_ event: NSEvent) -> Int {
        var bits = 0
        if event.modifierFlags.contains(.shift) { bits |= 4 }
        if event.modifierFlags.contains(.control) { bits |= 16 }
        return bits
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), let index = linkIndex(at: event.locationInWindow) {
            onLinkActivate?(index)
            return
        }
        if reportsMouse(event) {
            window?.makeFirstResponder(self)
            pressedMouseButton = 0
            sendMouse(button: Self.modifierBits(event), event: event, pressed: true)
            return
        }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if reportsMouse(event), pressedMouseButton != nil {
            if mouseTrackingMode != .x10 {
                sendMouse(button: 32 + Self.modifierBits(event), event: event, pressed: true)
            }
            return
        }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if pressedMouseButton != nil {
            pressedMouseButton = nil
            if reportsMouse(event) {
                sendMouse(button: Self.modifierBits(event), event: event, pressed: false)
            }
            return
        }
        super.mouseUp(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        if reportsMouse(event) {
            sendMouse(button: 2 + Self.modifierBits(event), event: event, pressed: true)
            return
        }
        super.rightMouseDown(with: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        if reportsMouse(event) {
            sendMouse(button: 2 + Self.modifierBits(event), event: event, pressed: false)
            return
        }
        super.rightMouseUp(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard reportsMouse(event) else {
            super.scrollWheel(with: event)
            return
        }
        // Trackpads report small precise deltas; about one terminal line per 12 points.
        scrollRemainder += event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 12 : event.scrollingDeltaY
        let steps = Int(scrollRemainder.rounded(.towardZero))
        guard steps != 0 else { return }
        scrollRemainder -= CGFloat(steps)
        let button = steps > 0 ? 64 : 65
        for _ in 0..<min(abs(steps), 8) {
            sendMouse(button: button, event: event, pressed: true)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            cursorGuard.reset()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func addCursorRect(_ rect: NSRect, cursor object: NSCursor) {
        // Legacy cursor rects ignore same-window SwiftUI overlays; cursorUpdate + mouseMoved enforce hit-testing.
    }

    override func cursorUpdate(with event: NSEvent) {
        cursorGuard.handleCursorUpdate(
            in: self,
            event: event,
            overrideCursor: mouseTrackingMode != .none ? .arrow : nil
        ) { super.cursorUpdate(with: $0) }
    }

    override func mouseMoved(with event: NSEvent) {
        cursorGuard.handleMouseMoved(
            in: self,
            event: event,
            overrideCursor: mouseTrackingMode != .none ? .arrow : nil,
            callSuperCursorUpdate: { super.cursorUpdate(with: $0) },
            callSuperMouseMoved: { super.mouseMoved(with: $0) }
        )
    }

    override func mouseExited(with event: NSEvent) {
        cursorGuard.handleMouseExited(in: self, event: event) { super.mouseExited(with: $0) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command), !flags.contains(.control), !flags.contains(.option) else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "f" where onFindShortcut != nil:
            onFindShortcut?()
            return true
        case "v":
            paste(nil)
            return true
        case "k":
            onClear?()
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }

    override func paste(_ sender: Any?) {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        // Shells take Return, not newline, as the end of a pasted line.
        onInput?(text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r"))
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)) {
            return NSPasteboard.general.string(forType: .string) != nil
        }
        return super.validateUserInterfaceItem(item)
    }

    // MARK: Text input (IME composition such as Korean)

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        markedBuffer = ""
        onMarkedTextChange?("")
        if !text.isEmpty { onInput?(text) }
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        markedBuffer = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        onMarkedTextChange?(markedBuffer)
    }

    override func unmarkText() {
        if !markedBuffer.isEmpty { onInput?(markedBuffer) }
        markedBuffer = ""
        onMarkedTextChange?("")
    }

    override func hasMarkedText() -> Bool { !markedBuffer.isEmpty }

    override func markedRange() -> NSRange {
        markedBuffer.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: cursorCharacterIndex, length: (markedBuffer as NSString).length)
    }

    override func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let layoutManager, let textContainer, let window else { return .zero }
        let length = textStorage?.length ?? 0
        let index = min(cursorCharacterIndex, max(0, length - 1))
        var rect: NSRect
        if length == 0 {
            rect = NSRect(x: 0, y: 0, width: 1, height: 16)
        } else {
            let glyphRange = layoutManager.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil)
            rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        }
        rect.origin.x += textContainerOrigin.x
        rect.origin.y += textContainerOrigin.y
        return window.convertToScreen(convert(rect, to: nil))
    }

    override func doCommand(by selector: Selector) {
        switch selector {
        case #selector(insertNewline(_:)): onInput?("\r")
        case #selector(deleteBackward(_:)): onInput?("\u{7F}")
        case #selector(deleteForward(_:)): onInput?("\u{1B}[3~")
        case #selector(insertTab(_:)): onInput?("\t")
        case #selector(insertBacktab(_:)): onInput?("\u{1B}[Z")
        case #selector(cancelOperation(_:)): onInput?("\u{1B}")
        case #selector(moveUp(_:)): onInput?("\u{1B}[A")
        case #selector(moveDown(_:)): onInput?("\u{1B}[B")
        case #selector(moveRight(_:)): onInput?("\u{1B}[C")
        case #selector(moveLeft(_:)): onInput?("\u{1B}[D")
        default: break
        }
    }
}

struct MorphInteractiveTerminalRepresentable: NSViewRepresentable {
    let lines: [TerminalStyledLine]
    let revision: Int
    let cursor: CodeTerminalCursorState?
    let decorations: MorphTerminalDecorations
    let mouseTrackingMode: TerminalMouseMode
    let sgrMouseMode: Bool
    let onOpenLink: (@MainActor (TerminalLinkMatch) -> Void)?
    let onFindShortcut: (() -> Void)?
    let onInput: @MainActor (String) -> Void
    let onResize: @MainActor (Int, Int) -> Void
    let onClear: @MainActor () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MorphTerminalScrollView {
        let coordinator = context.coordinator
        let scrollView = MorphTerminalScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.scrollerStyle = .overlay

        let textView = MorphInteractiveTerminalNSView(frame: .zero)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = false
        textView.usesFindBar = true
        textView.allowsUndo = false
        textView.textContainerInset = NSSize(width: Coordinator.inset.width, height: Coordinator.inset.height)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.selectedTextAttributes = [.backgroundColor: MorphTerminalPalette.selectionBackground]
        textView.insertionPointColor = .clear
        textView.setAccessibilityLabel(L("Terminal"))

        scrollView.documentView = textView
        coordinator.scrollView = scrollView
        coordinator.textView = textView
        coordinator.callbacks = (onInput, onResize, onClear)

        textView.onInput = { [weak coordinator] in coordinator?.callbacks?.input($0) }
        textView.onClear = { [weak coordinator] in coordinator?.callbacks?.clear() }
        textView.onFocusChange = { [weak coordinator] focused in coordinator?.setFocused(focused) }
        textView.onMarkedTextChange = { [weak coordinator] text in coordinator?.setMarkedText(text) }
        textView.onLinkActivate = { [weak coordinator] index in coordinator?.activateLink(at: index) }
        textView.gridCell = { [weak coordinator] point in coordinator?.gridCell(at: point) }
        scrollView.onSizeChange = { [weak coordinator] in coordinator?.scheduleResize() }
        applyOptions(to: textView, coordinator: coordinator)

        coordinator.render(lines: lines, revision: revision, cursor: cursor, decorations: decorations, force: true)
        DispatchQueue.main.async { [weak coordinator, weak textView, weak scrollView] in
            guard let textView, let scrollView, !scrollView.isHidden, let window = textView.window else { return }
            window.makeFirstResponder(textView)
            coordinator?.scheduleResize()
        }
        return scrollView
    }

    func updateNSView(_ nsView: MorphTerminalScrollView, context: Context) {
        context.coordinator.callbacks = (onInput, onResize, onClear)
        let isEnabled = context.environment.isEnabled
        if nsView.isHidden != !isEnabled {
            nsView.isHidden = !isEnabled
        }
        if let textView = context.coordinator.textView {
            applyOptions(to: textView, coordinator: context.coordinator)
            if !isEnabled, textView.window?.firstResponder === textView {
                textView.window?.makeFirstResponder(nil)
            }
        }
        context.coordinator.render(lines: lines, revision: revision, cursor: cursor, decorations: decorations, force: false)
    }

    private func applyOptions(to textView: MorphInteractiveTerminalNSView, coordinator: Coordinator) {
        coordinator.onOpenLink = onOpenLink
        textView.onFindShortcut = onFindShortcut
        textView.sgrMouseMode = sgrMouseMode
        if textView.mouseTrackingMode != mouseTrackingMode {
            textView.mouseTrackingMode = mouseTrackingMode
            textView.window?.invalidateCursorRects(for: textView)
        }
    }

    static func dismantleNSView(_ nsView: MorphTerminalScrollView, coordinator: Coordinator) {
        coordinator.resizeTask?.cancel()
    }

    @MainActor
    final class Coordinator {
        static let inset = CGSize(width: 10, height: 8)

        weak var scrollView: MorphTerminalScrollView?
        weak var textView: MorphInteractiveTerminalNSView?
        var callbacks: (input: @MainActor (String) -> Void, resize: @MainActor (Int, Int) -> Void, clear: @MainActor () -> Void)?
        var resizeTask: Task<Void, Never>?
        var onOpenLink: (@MainActor (TerminalLinkMatch) -> Void)?

        private var lastLines: [TerminalStyledLine] = []
        private var lastRevision: Int = -1
        private var lastCursor: CodeTerminalCursorState?
        private var lastDecorations: MorphTerminalDecorations = .none
        private var focused = false
        private var markedText = ""
        private var lastGrid: (cols: Int, rows: Int)?

        private let regularFont = NSFont.monospacedSystemFont(ofSize: MorphTerminalSurface.fontSize, weight: .regular)
        private let boldFont = NSFont.monospacedSystemFont(ofSize: MorphTerminalSurface.fontSize, weight: .bold)
        private lazy var italicFont: NSFont = NSFontManager.shared.convert(regularFont, toHaveTrait: .italicFontMask)
        private lazy var boldItalicFont: NSFont = NSFontManager.shared.convert(boldFont, toHaveTrait: .italicFontMask)
        private lazy var lineHeight: CGFloat = ceil(NSLayoutManager().defaultLineHeight(for: regularFont))
        private lazy var cellWidth: CGFloat = ("W" as NSString).size(withAttributes: [.font: regularFont]).width
        private lazy var paragraph: NSParagraphStyle = {
            let p = NSMutableParagraphStyle()
            p.minimumLineHeight = lineHeight
            p.maximumLineHeight = lineHeight
            p.lineBreakMode = .byCharWrapping
            return p
        }()

        func setFocused(_ value: Bool) {
            guard focused != value else { return }
            focused = value
            render(lines: lastLines, revision: lastRevision, cursor: lastCursor, decorations: lastDecorations, force: true)
        }

        func setMarkedText(_ value: String) {
            guard markedText != value else { return }
            markedText = value
            render(lines: lastLines, revision: lastRevision, cursor: lastCursor, decorations: lastDecorations, force: true)
        }

        func activateLink(at index: Int) {
            guard lastDecorations.links.indices.contains(index) else { return }
            onOpenLink?(lastDecorations.links[index])
        }

        /// The 1-based column and screen row under a point in the text view, counting rows from the top of the
        /// screen below the scrollback.
        func gridCell(at point: NSPoint) -> (col: Int, row: Int)? {
            guard let textView else { return nil }
            let origin = textView.textContainerOrigin
            let lineIndex = Int(floor((point.y - origin.y) / max(lineHeight, 1)))
            let column = Int(floor((point.x - origin.x) / max(cellWidth, 1)))
            guard lineIndex >= 0, column >= 0 else { return nil }
            let screenTop = lastCursor?.isAlternateScreen == true ? 0 : (lastLines.firstIndex(where: { !$0.isScrollback }) ?? lastLines.count)
            let row = lineIndex - screenTop + 1
            guard row >= 1 else { return nil }
            let maxRow = lastCursor?.rows ?? Int.max
            let maxColumn = lastCursor?.columns ?? Int.max
            return (min(column + 1, maxColumn), min(row, maxRow))
        }

        func render(lines: [TerminalStyledLine], revision: Int, cursor: CodeTerminalCursorState?, decorations: MorphTerminalDecorations, force: Bool) {
            guard let textView, let scrollView, let storage = textView.textStorage else { return }
            let sameLines = (revision > 0 && revision == lastRevision) || (revision == 0 && lines == lastLines)
            if !force, sameLines, cursor == lastCursor, decorations == lastDecorations { return }
            let activeMatchChanged = decorations.activeMatch != lastDecorations.activeMatch
                || decorations.searchMatches.isEmpty != lastDecorations.searchMatches.isEmpty
            lastLines = lines
            lastRevision = revision
            lastCursor = cursor
            lastDecorations = decorations

            let wasAtBottom = isAtBottom(scrollView)
            let savedSelection = textView.selectedRanges
            let built = build(lines: lines, cursor: cursor)
            let activeRange = decorate(built.text, lineStarts: built.lineStarts, decorations: decorations)
            storage.beginEditing()
            storage.setAttributedString(built.text)
            storage.endEditing()
            textView.cursorCharacterIndex = built.cursorIndex

            let length = storage.length
            let restored = savedSelection.compactMap { value -> NSValue? in
                let range = value.rangeValue
                guard range.length > 0, NSMaxRange(range) <= length else { return nil }
                return value
            }
            textView.selectedRanges = restored.isEmpty ? [NSValue(range: NSRange(location: min(built.cursorIndex, length), length: 0))] : restored

            if let activeRange, activeMatchChanged {
                if let container = textView.textContainer {
                    textView.layoutManager?.ensureLayout(for: container)
                }
                textView.scrollRangeToVisible(activeRange)
            } else if wasAtBottom || (force && lastGrid == nil) {
                if let container = textView.textContainer {
                    textView.layoutManager?.ensureLayout(for: container)
                }
                textView.scrollToEndOfDocument(nil)
            }
        }

        /// Underlines links and highlights search matches, and returns the range of the active match.
        private func decorate(_ text: NSMutableAttributedString, lineStarts: [Int], decorations: MorphTerminalDecorations) -> NSRange? {
            let length = text.length
            func range(lineIndex: Int, location: Int, length matchLength: Int) -> NSRange? {
                guard lineStarts.indices.contains(lineIndex) else { return nil }
                let start = lineStarts[lineIndex] + location
                guard start >= 0, start < length else { return nil }
                return NSRange(location: start, length: min(matchLength, length - start))
            }
            for (index, link) in decorations.links.enumerated() {
                guard let linkRange = range(lineIndex: link.lineIndex, location: link.utf16Location, length: link.utf16Length) else { continue }
                text.addAttributes([
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    MorphInteractiveTerminalNSView.linkIndexKey: index,
                ], range: linkRange)
            }
            var activeRange: NSRange?
            for (index, match) in decorations.searchMatches.enumerated() {
                guard let matchRange = range(lineIndex: match.lineIndex, location: match.utf16Location, length: match.utf16Length) else { continue }
                if index == decorations.activeSearchMatchIndex {
                    text.addAttributes([
                        .backgroundColor: MorphTerminalHighlight.activeMatch,
                        .foregroundColor: MorphTerminalHighlight.activeMatchForeground,
                    ], range: matchRange)
                    activeRange = matchRange
                } else {
                    text.addAttribute(.backgroundColor, value: MorphTerminalHighlight.match, range: matchRange)
                }
            }
            return activeRange
        }

        private func isAtBottom(_ scrollView: NSScrollView) -> Bool {
            guard let doc = scrollView.documentView else { return true }
            let visible = scrollView.contentView.bounds
            return visible.maxY >= doc.frame.height - lineHeight * 1.5
        }

        private func build(lines: [TerminalStyledLine], cursor: CodeTerminalCursorState?) -> (text: NSMutableAttributedString, cursorIndex: Int, lineStarts: [Int]) {
            let out = NSMutableAttributedString()
            var lineStarts: [Int] = []
            let cursorLine = MorphTerminalLayout.cursorLineIndex(lines: lines, cursor: cursor)
            let lineCount = max(lines.count, (cursorLine ?? -1) + 1)
            var cursorIndex = 0
            let baseAttributes: [NSAttributedString.Key: Any] = [
                .font: regularFont,
                .foregroundColor: MorphTerminalPalette.defaultForeground,
                .paragraphStyle: paragraph,
            ]
            for index in 0..<lineCount {
                if index > 0 { out.append(NSAttributedString(string: "\n", attributes: baseAttributes)) }
                lineStarts.append(out.length)
                let line = index < lines.count ? lines[index] : TerminalStyledLine(spans: [], isScrollback: false)
                let isCursorLine = index == cursorLine
                let segments = MorphTerminalLayout.segments(for: line, cursorCell: isCursorLine ? cursor?.column : nil)
                for segment in segments {
                    if segment.isCursor {
                        cursorIndex = out.length
                        if !markedText.isEmpty {
                            var marked = baseAttributes
                            marked[.underlineStyle] = NSUnderlineStyle.single.rawValue
                            marked[.backgroundColor] = MorphTerminalPalette.markedTextBackground
                            out.append(NSAttributedString(string: markedText, attributes: marked))
                        }
                    }
                    out.append(NSAttributedString(string: segment.text, attributes: attributes(for: segment)))
                }
            }
            return (out, cursorIndex, lineStarts)
        }

        private func attributes(for segment: MorphTerminalSegment) -> [NSAttributedString.Key: Any] {
            let style = segment.style
            let colors = MorphTerminalPalette.resolve(style, isCursor: segment.isCursor, focused: focused)
            let font: NSFont
            switch (style.bold, style.italic) {
            case (true, true): font = boldItalicFont
            case (true, false): font = boldFont
            case (false, true): font = italicFont
            case (false, false): font = regularFont
            }
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: colors.fg,
                .paragraphStyle: paragraph,
            ]
            if let bg = colors.bg { attrs[.backgroundColor] = bg }
            if style.underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            return attrs
        }

        /// Reports the grid that fits the pane after the size settles for a moment.
        func scheduleResize() {
            resizeTask?.cancel()
            resizeTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled else { return }
                self?.reportGrid()
            }
        }

        private func reportGrid() {
            guard let scrollView else { return }
            let size = scrollView.contentSize
            guard size.width > 40, size.height > 30 else { return }
            let cols = Int(floor((size.width - Self.inset.width * 2) / max(cellWidth, 1)))
            let rows = Int(floor((size.height - Self.inset.height * 2) / max(lineHeight, 1)))
            guard cols > 0, rows > 0 else { return }
            if let lastGrid, lastGrid.cols == cols, lastGrid.rows == rows { return }
            lastGrid = (cols, rows)
            callbacks?.resize(cols, rows)
        }
    }
}

#else

// MARK: - iOS Terminal

/// Touch terminal: styled ANSI lines, a command field, and a key row for Esc, Tab, Ctrl+C, arrows and Clear.
struct MorphTerminalTouchView: View {
    let lines: [TerminalStyledLine]
    var revision: Int = 0
    let cursor: CodeTerminalCursorState?
    let isRunning: Bool
    var decorations: MorphTerminalDecorations = .none
    var onOpenLink: (@MainActor (TerminalLinkMatch) -> Void)? = nil
    let onInput: @MainActor (String) -> Void
    let onResize: @MainActor (Int, Int) -> Void
    let onClear: @MainActor () -> Void

    @State private var isAtBottom = true
    @State private var grid: MorphTerminalGrid = MorphTerminalGrid(cols: 0, rows: 0)
    @State private var focusToken = 0
    @State private var fieldFocused = false

    private static let font = UIFont.monospacedSystemFont(ofSize: MorphTerminalSurface.fontSize, weight: .regular)
    private static let cellWidth: CGFloat = ("W" as NSString).size(withAttributes: [.font: font]).width
    private static let lineHeight: CGFloat = ceil(font.lineHeight)
    private static let inset: CGFloat = 10

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            let cursorLine = MorphTerminalLayout.cursorLineIndex(lines: lines, cursor: cursor)
                            let count = max(lines.count, (cursorLine ?? -1) + 1)
                            ForEach(0..<count, id: \.self) { index in
                                let line = index < lines.count ? lines[index] : TerminalStyledLine(spans: [], isScrollback: false)
                                Text(attributed(line, lineIndex: index, cursorCell: index == cursorLine ? cursor?.column : nil))
                                    .lineLimit(nil)
                                    .frame(maxWidth: .infinity, minHeight: Self.lineHeight, alignment: .leading)
                                    .id(index)
                            }
                            Color.clear.frame(height: 1).id("terminal-end")
                        }
                        .padding(Self.inset)
                        .textSelection(.enabled)
                    }
                    .defaultScrollAnchor(.bottom)
                    .onScrollGeometryChange(for: Bool.self) { g in
                        g.contentOffset.y + g.containerSize.height >= g.contentSize.height - Self.lineHeight * 2
                    } action: { _, atBottom in
                        isAtBottom = atBottom
                    }
                    .onChange(of: revision) { _, _ in
                        if isAtBottom, decorations.activeMatch == nil { proxy.scrollTo("terminal-end", anchor: .bottom) }
                    }
                    .onChange(of: decorations.activeMatch) { _, match in
                        guard let match else { return }
                        withAnimation(AnymorphMotion.fast) { proxy.scrollTo(match.lineIndex, anchor: .center) }
                    }
                    .environment(\.openURL, OpenURLAction { url in
                        openTappedLink(url)
                        return .handled
                    })
                    .onTapGesture { focusToken &+= 1 }
                }
                .onAppear { updateGrid(geo.size) }
                .onChange(of: geo.size) { _, size in updateGrid(size) }
            }
            .task(id: grid) {
                guard grid.cols > 0, grid.rows > 0 else { return }
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled else { return }
                onResize(grid.cols, grid.rows)
            }

            keyRow
            MorphTerminalTouchInputRow(
                isRunning: isRunning,
                focusToken: focusToken,
                onFocusChange: { fieldFocused = $0 },
                onInput: onInput
            )
        }
    }

    private func updateGrid(_ size: CGSize) {
        let cols = Int(floor((size.width - Self.inset * 2) / max(Self.cellWidth, 1)))
        let rows = Int(floor((size.height - Self.inset * 2) / max(Self.lineHeight, 1)))
        let next = MorphTerminalGrid(cols: max(cols, 0), rows: max(rows, 0))
        if next != grid { grid = next }
    }

    /// Links in the text carry this scheme and the link's index, so a tap opens the link it came from.
    private static let linkScheme = "morph-terminal-link"

    private func openTappedLink(_ url: URL) {
        guard url.scheme == Self.linkScheme, let index = Int(url.host() ?? ""), decorations.links.indices.contains(index) else { return }
        onOpenLink?(decorations.links[index])
    }

    private func attributed(_ line: TerminalStyledLine, lineIndex: Int, cursorCell: Int?) -> AttributedString {
        var out = AttributedString()
        for segment in MorphTerminalLayout.segments(for: line, cursorCell: cursorCell) {
            var part = AttributedString(segment.text)
            let style = segment.style
            let colors = MorphTerminalPalette.resolve(style, isCursor: segment.isCursor, focused: fieldFocused)
            var font = Font.system(size: MorphTerminalSurface.fontSize, design: .monospaced)
            if style.bold { font = font.bold() }
            if style.italic { font = font.italic() }
            part.font = font
            part.foregroundColor = Color(uiColor: colors.fg)
            if let bg = colors.bg { part.backgroundColor = Color(uiColor: bg) }
            if style.underline { part.underlineStyle = .single }
            out.append(part)
        }
        if out.characters.isEmpty { out = AttributedString(" ") }
        decorate(&out, lineIndex: lineIndex)
        return out
    }

    /// Underlines the line's links and highlights its search matches, by UTF-16 range.
    private func decorate(_ out: inout AttributedString, lineIndex: Int) {
        let lineLinks = decorations.indexedLinks(onLine: lineIndex)
        let lineMatches = decorations.matches(onLine: lineIndex)
        guard !lineLinks.isEmpty || !lineMatches.isEmpty else { return }
        let plain = String(out.characters)
        func range(location: Int, length: Int) -> Range<AttributedString.Index>? {
            let utf16 = plain.utf16
            guard location >= 0, location < utf16.count else { return nil }
            let lower = utf16.index(utf16.startIndex, offsetBy: location)
            let upper = utf16.index(lower, offsetBy: min(length, utf16.count - location))
            guard let start = AttributedString.Index(lower, within: out), let end = AttributedString.Index(upper, within: out) else { return nil }
            return start..<end
        }
        for (index, link) in lineLinks {
            guard let linkRange = range(location: link.utf16Location, length: link.utf16Length) else { continue }
            out[linkRange].underlineStyle = .single
            out[linkRange].link = URL(string: "\(Self.linkScheme)://\(index)")
        }
        for (match, isActive) in lineMatches {
            guard let matchRange = range(location: match.utf16Location, length: match.utf16Length) else { continue }
            out[matchRange].backgroundColor = Color(uiColor: isActive ? MorphTerminalHighlight.activeMatch : MorphTerminalHighlight.match)
            if isActive { out[matchRange].foregroundColor = Color(uiColor: MorphTerminalHighlight.activeMatchForeground) }
        }
    }

    private var keyRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                keyButton("Esc") { onInput("\u{1B}") }
                keyButton("Tab") { onInput("\t") }
                keyButton("Ctrl+C") { onInput("\u{03}") }
                keyButton("Ctrl+D") { onInput("\u{04}") }
                keyButton("↑") { onInput("\u{1B}[A") }
                keyButton("↓") { onInput("\u{1B}[B") }
                keyButton("←") { onInput("\u{1B}[D") }
                keyButton("→") { onInput("\u{1B}[C") }
                keyButton(L("Clear")) { onClear() }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(AnymorphColor.bgGrouped)
        .overlay(alignment: .top) { AnymorphDivider() }
    }

    private func keyButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary, monospaced: true)
                .padding(.horizontal, 10)
                .frame(minHeight: 28)
                .background(
                    RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                        .fill(AnymorphColor.bgCard)
                        .overlay(RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous).strokeBorder(AnymorphColor.strokeLight, lineWidth: 1))
                )
        }
        .buttonStyle(.morphPlain)
        .disabled(!isRunning)
    }

}

/// Isolates iOS terminal command input state so keystrokes never re-evaluate the terminal `LazyVStack`.
private struct MorphTerminalTouchInputRow: View {
    let isRunning: Bool
    let focusToken: Int
    let onFocusChange: (Bool) -> Void
    let onInput: @MainActor (String) -> Void

    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Text("$")
                .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgTertiary, monospaced: true)
            TextField(L("Enter command (Return to run)"), text: $draft)
                .textFieldStyle(.plain)
                .font(AnymorphFonts.font(.footnote, weight: .base, monospaced: true))
                .foregroundStyle(AnymorphColor.fgPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.send)
                .focused($fieldFocused)
                .onSubmit(submit)
            Button(action: submit) {
                MorphLucideIcon(.cornerDownRight, size: 13)
            }
            .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
            .disabled(!isRunning)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(AnymorphColor.bgGrouped)
        .onChange(of: focusToken) { _, _ in
            fieldFocused = true
        }
        .onChange(of: fieldFocused) { _, focused in
            onFocusChange(focused)
        }
    }

    private func submit() {
        let line = draft
        draft = ""
        onInput(line + "\r")
        fieldFocused = true
    }
}

struct MorphTerminalGrid: Equatable, Hashable {
    let cols: Int
    let rows: Int
}

#endif
