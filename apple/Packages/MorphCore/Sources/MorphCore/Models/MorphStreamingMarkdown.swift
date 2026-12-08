import Foundation

/// Keeps Markdown that is still streaming from flashing its raw syntax.
///
/// The text arrives a few characters at a time, so its last line is often cut in the middle of a span: `**bold`,
/// `` `code ``, `[link](ur`, a table header whose separator row has not come yet, or a bare `#` or `-`. Rendered
/// as is, those show their markers until the closing characters land. `stabilize` rewrites only that last line so it
/// renders the way it will once it is complete. Fenced code is left to the renderer, which already draws an open fence.
public enum MorphStreamingMarkdown {
    /// Splits streaming Markdown into a completed top-level block prefix (`stable`) that will not change as more
    /// characters stream in, and an active trailing section (`liveTail`). Splitting at the last blank-line boundary
    /// outside fenced code blocks lets the UI render completed paragraphs/code blocks from `RenderCache` while
    /// re-parsing only the active tail paragraph per tick.
    public static func splitStablePrefix(_ text: String) -> (stable: String, liveTail: String) {
        guard !text.isEmpty else { return ("", "") }
        let lines = text.components(separatedBy: "\n")
        var openFenceChar: Character? = nil
        var openFenceLen = 0
        var lastBoundary: Int? = nil
        var sawNonEmptyBefore = false

        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let fenceChar = openFenceChar {
                let run = trimmed.prefix(while: { $0 == fenceChar }).count
                if run >= openFenceLen && trimmed.dropFirst(run).trimmingCharacters(in: .whitespaces).isEmpty {
                    openFenceChar = nil
                    openFenceLen = 0
                }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let ch: Character = trimmed.hasPrefix("~~~") ? "~" : "`"
                let run = trimmed.prefix(while: { $0 == ch }).count
                if run >= 3 {
                    openFenceChar = ch
                    openFenceLen = run
                    sawNonEmptyBefore = true
                    continue
                }
            }
            if trimmed.isEmpty {
                if sawNonEmptyBefore {
                    lastBoundary = index
                }
            } else {
                sawNonEmptyBefore = true
            }
        }

        guard let boundary = lastBoundary else { return ("", text) }
        var stableEnd = boundary
        while stableEnd > 0 && lines[stableEnd - 1].trimmingCharacters(in: .whitespaces).isEmpty {
            stableEnd -= 1
        }
        var tailStart = boundary + 1
        while tailStart < lines.count && lines[tailStart].trimmingCharacters(in: .whitespaces).isEmpty {
            tailStart += 1
        }
        guard stableEnd > 0, tailStart < lines.count else { return ("", text) }
        let stable = lines[..<stableEnd].joined(separator: "\n")
        let tail = lines[tailStart...].joined(separator: "\n")
        return (stable, tail)
    }

    public static func stabilize(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var lines = text.components(separatedBy: "\n")
        let fenceLines = lines.filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }.count
        if fenceLines % 2 == 1 { return text }

        let last = lines.removeLast()
        let trimmed = last.trimmingCharacters(in: .whitespaces)
        let previous = lines.last?.trimmingCharacters(in: .whitespaces) ?? ""

        // A table row needs the header and separator above it; a header alone is held until its separator comes.
        let holdsLine = trimmed.hasPrefix("|") ? !previous.hasPrefix("|") : isMarkerOnly(trimmed)
        let rewritten = holdsLine ? "" : closeInline(last)
        if rewritten.trimmingCharacters(in: .whitespaces).isEmpty {
            return trimTrailingWhitespace(lines.joined(separator: "\n"))
        }
        lines.append(rewritten)
        return lines.joined(separator: "\n")
    }

    /// A line holding only a block marker so far: `#`, `-`, `>`, `1.`, `|`, a backtick or two.
    private static func isMarkerOnly(_ trimmed: String) -> Bool {
        guard !trimmed.isEmpty else { return false }
        if trimmed.allSatisfy({ "#->*+|`".contains($0) || $0 == " " }) { return true }
        if trimmed.hasSuffix("."), trimmed.dropLast().allSatisfy(\.isNumber), trimmed.count <= 4 { return true }
        return false
    }

    private enum Marker: Equatable {
        case code, bold, italic, strike

        var token: String {
            switch self {
            case .code: return "`"
            case .bold: return "**"
            case .italic: return "*"
            case .strike: return "~~"
            }
        }
    }

    private static func closeInline(_ line: String) -> String {
        let original = Array(line)
        var chars = dropUnfinishedLink(original)

        // Leave a bullet's `* ` marker out of emphasis.
        var start = 0
        while start < chars.count, chars[start] == " " { start += 1 }
        if start + 1 < chars.count, chars[start] == "*" || chars[start] == "-" || chars[start] == "+", chars[start + 1] == " " {
            start += 2
        }

        var open: [(marker: Marker, index: Int)] = []
        var i = start
        while i < chars.count {
            let c = chars[i]
            let inCode = open.last?.marker == .code
            if c == "\\" && !inCode {
                i += 2
                continue
            }
            if c == "`" {
                toggle(.code, at: i, in: &open)
                i += 1
                continue
            }
            if inCode {
                i += 1
                continue
            }
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if c == "*" && next == "*" {
                toggle(.bold, at: i, in: &open)
                i += 2
                continue
            }
            if c == "~" && next == "~" {
                toggle(.strike, at: i, in: &open)
                i += 2
                continue
            }
            if c == "*" {
                let previous: Character? = i > 0 ? chars[i - 1] : nil
                let closes = open.contains { $0.marker == .italic } && previous.map { !$0.isWhitespace } == true
                let opens = next.map { !$0.isWhitespace } == true
                if closes || opens {
                    toggle(.italic, at: i, in: &open)
                }
            }
            i += 1
        }

        guard !open.isEmpty else {
            return chars == original ? line : trimTrailingWhitespace(String(chars))
        }
        // An opener with nothing after it yet is dropped; anything else gets its closers in reverse order.
        while let lastOpen = open.last,
              chars[(lastOpen.index + lastOpen.marker.token.count)...].allSatisfy(\.isWhitespace) {
            chars.removeSubrange(lastOpen.index...)
            open.removeLast()
        }
        var result = trimTrailingWhitespace(String(chars))
        for entry in open.reversed() {
            result += entry.marker.token
        }
        return result
    }

    private static func toggle(_ marker: Marker, at index: Int, in open: inout [(marker: Marker, index: Int)]) {
        if let found = open.lastIndex(where: { $0.marker == marker }) {
            open.remove(at: found)
        } else {
            open.append((marker, index))
        }
    }

    /// `[text` and `[text](partial-url` show just `text`; an unfinished image is held back whole.
    private static func dropUnfinishedLink(_ chars: [Character]) -> [Character] {
        guard let bracket = chars.lastIndex(of: "[") else { return chars }
        let isImage = bracket > 0 && chars[bracket - 1] == "!"
        let after = chars[(bracket + 1)...]
        if let close = after.firstIndex(of: "]") {
            let rest = chars[(close + 1)...]
            guard rest.first == "(" else { return chars }
            if rest.contains(")") { return chars }
            if isImage { return Array(chars[..<(bracket - 1)]) }
            return Array(chars[..<bracket]) + Array(chars[(bracket + 1)..<close])
        }
        if isImage { return Array(chars[..<(bracket - 1)]) }
        return Array(chars[..<bracket]) + Array(after)
    }

    private static func trimTrailingWhitespace(_ text: String) -> String {
        var result = text
        while let last = result.last, last.isWhitespace { result.removeLast() }
        return result
    }
}
