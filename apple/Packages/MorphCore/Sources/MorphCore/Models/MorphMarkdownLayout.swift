import Foundation

/// Pure layout rules for `MorphMarkdownText`: distinguishes standalone emphasis lead lines (such as
/// `**Next: ...**` or `**PR #125 배포 완료**`) from ordinary paragraphs and computes hierarchical top
/// spacing between adjacent blocks so line wraps, list items, paragraphs, and sections read at distinct
/// visual rhythms.
public enum MorphMarkdownLayout {
    public enum BlockKind: Equatable, Sendable {
        case heading(Int)
        case paragraph(isStandaloneEmphasis: Bool)
        case bullet(depth: Int)
        case task(depth: Int)
        case numbered(depth: Int)
        case quote
        case code
        case images
        case rule
        case table
        case math

        public static var bullet: BlockKind { .bullet(depth: 0) }
        public static var task: BlockKind { .task(depth: 0) }
        public static var numbered: BlockKind { .numbered(depth: 0) }

        public var isList: Bool {
            listDepth != nil
        }

        /// A block drawn as its own box or band: a code block (or the link card one link becomes), a table, a quote or
        /// pictures.
        public var isBlockContainer: Bool {
            switch self {
            case .code, .table, .quote, .images, .math:
                return true
            default:
                return false
            }
        }

        public var listDepth: Int? {
            switch self {
            case .bullet(let depth), .task(let depth), .numbered(let depth):
                return depth
            default:
                return nil
            }
        }
    }

    /// Returns true when a trimmed paragraph is a single bold span (e.g. `**Next: ...**`),
    /// which acts as a compact subheading above its explanation or list.
    /// Rejects paragraphs that merely start and end with separate bold spans like `**A** and **B**`,
    /// or multi-line paragraphs.
    public static func isStandaloneEmphasisParagraph(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\n") else { return false }

        for delimiter in ["**", "__"] {
            guard trimmed.hasPrefix(delimiter), trimmed.hasSuffix(delimiter),
                  trimmed.count > delimiter.count * 2 else {
                continue
            }
            let innerStart = trimmed.index(trimmed.startIndex, offsetBy: delimiter.count)
            let innerEnd = trimmed.index(trimmed.endIndex, offsetBy: -delimiter.count)
            let inner = trimmed[innerStart..<innerEnd]
            guard !inner.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            // If the delimiter appears again inside, this is two separate spans (`**A** ... **B**`).
            if !inner.contains(delimiter) {
                return true
            }
        }
        return false
    }

    /// Top spacing (in points) before `current` given the immediately preceding block.
    /// Keeps line wraps tightest, list items moderately separated, paragraphs and block containers
    /// clearly separated, and headings / standalone emphasis lines anchored tightly to what follows them.
    public static func topSpacing(previous: BlockKind?, current: BlockKind) -> Double {
        guard let previous else { return 0 }

        switch current {
        case .heading(let level):
            if case .heading(let prevLevel) = previous, level > prevLevel {
                return 8
            }
            switch level {
            case 1: return 22
            case 2: return 20
            case 3: return 18
            default: return 16
            }

        case .paragraph(let isStandaloneEmphasis) where isStandaloneEmphasis:
            if case .heading = previous {
                return 7
            }
            return 16

        default:
            break
        }

        if case .heading(let prevLevel) = previous {
            if current.isBlockContainer {
                return 10
            }
            return prevLevel >= 4 ? 6 : 7
        }

        if case .paragraph(let wasEmphasis) = previous, wasEmphasis {
            // A boxed block keeps clear room under a lead line; only the lead's own body text hugs it.
            if current.isBlockContainer {
                return 10
            }
            return current.isList ? 6 : 5
        }

        if let prevDepth = previous.listDepth, let currDepth = current.listDepth {
            if currDepth > prevDepth {
                return 5
            }
            if currDepth < prevDepth {
                return 9
            }
            return currDepth > 0 ? 5 : 7
        }

        switch current {
        case .rule:
            return 14
        case .code, .table, .quote, .images, .math:
            return 14
        case .paragraph, .bullet, .task, .numbered, .heading:
            return 14
        }
    }

    /// Parses an ATX Markdown heading (`# ` through `###### `), stripping optional closing hashes.
    /// Also handles whitespace variants (tabs/NBSP), `**#### Heading**` wrappers, and missing space after `##`–`######`
    /// while keeping single-hash `#hashtag` tokens as plain text.
    public static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        var candidate = trimmed
        for delimiter in ["**", "__"] {
            if candidate.hasPrefix(delimiter), candidate.hasSuffix(delimiter),
               candidate.count > delimiter.count * 2 {
                let inner = String(candidate.dropFirst(delimiter.count).dropLast(delimiter.count))
                    .trimmingCharacters(in: .whitespaces)
                if inner.hasPrefix("#") {
                    candidate = inner
                    break
                }
            }
        }
        let level = candidate.prefix(while: { $0 == "#" }).count
        guard level >= 1, level <= 6 else { return nil }
        let afterHashes = candidate.dropFirst(level)
        guard let first = afterHashes.first else { return nil }
        if level == 1 {
            guard first.isWhitespace else { return nil }
        } else if !first.isWhitespace && first == "#" {
            return nil
        }
        var text = String(afterHashes).trimmingCharacters(in: .whitespaces)
        // Strip optional CommonMark closing `#` sequence preceded by whitespace.
        if text.hasSuffix("#") {
            let withoutTrailing = text.reversed().drop(while: { $0 == "#" })
            if let beforeHashes = withoutTrailing.first, beforeHashes.isWhitespace {
                text = String(withoutTrailing.reversed()).trimmingCharacters(in: .whitespaces)
            }
        }
        guard !text.isEmpty else { return nil }
        return (level, text)
    }

    /// Parses a Markdown bullet item (`- `, `* `, `+ `, `• ` with space, tab, or NBSP).
    public static func parseBulletMarker(_ trimmed: String) -> String? {
        guard let first = trimmed.first,
              first == "-" || first == "*" || first == "+" || first == "•" else {
            return nil
        }
        let after = trimmed.dropFirst()
        guard let ws = after.first, ws.isWhitespace else { return nil }
        let rest = String(after).trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : rest
    }

    /// Parses a GFM task list item (`- [x] `, `* [ ] `, `+ [X]\t`, etc.).
    public static func parseTaskMarker(_ trimmed: String) -> (checked: Bool, rest: String)? {
        guard let first = trimmed.first,
              first == "-" || first == "*" || first == "+" else {
            return nil
        }
        let afterBullet = trimmed.dropFirst()
        guard let ws = afterBullet.first, ws.isWhitespace else { return nil }
        let body = afterBullet.drop(while: { $0.isWhitespace })
        guard body.count >= 4 else { return nil }
        let idx0 = body.startIndex
        let idx1 = body.index(after: idx0)
        let idx2 = body.index(after: idx1)
        let idx3 = body.index(after: idx2)
        guard body[idx0] == "[", body[idx2] == "]", body[idx3].isWhitespace else { return nil }
        let mark = body[idx1]
        guard mark == " " || mark == "x" || mark == "X" else { return nil }
        let rest = String(body[body.index(after: idx3)...]).trimmingCharacters(in: .whitespaces)
        return (mark != " ", rest)
    }

    /// Parses an ordered list marker (`1. `, `1) `, `1.\t`, etc.).
    public static func parseNumberedMarker(_ trimmed: String) -> (marker: String, rest: String)? {
        var digits = ""
        var index = trimmed.startIndex
        while index < trimmed.endIndex, trimmed[index].isNumber, digits.count < 3 {
            digits.append(trimmed[index])
            index = trimmed.index(after: index)
        }
        guard !digits.isEmpty, index < trimmed.endIndex,
              trimmed[index] == "." || trimmed[index] == ")" else {
            return nil
        }
        let afterMarker = trimmed.index(after: index)
        guard afterMarker < trimmed.endIndex, trimmed[afterMarker].isWhitespace else { return nil }
        let rest = String(trimmed[trimmed.index(after: afterMarker)...]).trimmingCharacters(in: .whitespaces)
        return ("\(digits).", rest)
    }

    /// Returns true when a trimmed line is a valid GFM table delimiter row (e.g. `| --- | :---: | ---: |`).
    public static func isTableSeparatorRow(_ trimmed: String) -> Bool {
        guard trimmed.contains("-") else { return false }
        let cells = splitTableRow(trimmed)
        guard !cells.isEmpty else { return false }
        return cells.allSatisfy { cell in
            guard !cell.isEmpty else { return false }
            var body = cell[...]
            if body.hasPrefix(":") { body = body.dropFirst() }
            if body.hasSuffix(":") { body = body.dropLast() }
            return !body.isEmpty && body.allSatisfy { $0 == "-" }
        }
    }

    /// Splits a Markdown table row into trimmed cells, preserving escaped pipes (`\|`).
    public static func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|"), !s.hasSuffix("\\|") { s.removeLast() }
        var cells: [String] = []
        var current = ""
        var escaped = false
        for ch in s {
            if escaped {
                current.append(ch == "|" ? "|" : "\\\(ch)")
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        if escaped { current.append("\\") }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    /// Returns true for Markdown thematic breaks (`---`, `***`, `___`, with optional spaces).
    public static func isHorizontalRule(_ trimmed: String) -> Bool {
        var marker: UInt8 = 0
        var count = 0
        for b in trimmed.utf8 {
            if b == 0x20 || b == 0x09 { continue }
            if marker == 0 {
                guard b == 0x2D || b == 0x2A || b == 0x5F else { return false } // '-', '*', '_'
                marker = b
                count = 1
            } else if b == marker {
                count += 1
            } else {
                return false
            }
        }
        return count >= 3
    }

    /// Counts leading indentation columns (space = 1, tab = 2).
    public static func leadingIndentColumns(_ line: String) -> Int {
        var cols = 0
        for ch in line {
            if ch == " " {
                cols += 1
            } else if ch == "\t" {
                cols += 2
            } else {
                break
            }
        }
        return cols
    }

    /// Maps raw leading space/tab columns onto a normalized nesting depth (0...4) so both 2-space and 4-space
    /// Markdown lists indent one visual level per nesting step.
    public static func resolveListDepth(columns: Int, indentStack: inout [Int]) -> Int {
        if indentStack.isEmpty {
            indentStack = [columns]
            return 0
        }
        if columns > indentStack[indentStack.count - 1] {
            indentStack.append(columns)
            return min(indentStack.count - 1, 4)
        }
        while indentStack.count > 1, indentStack[indentStack.count - 1] > columns {
            indentStack.removeLast()
        }
        if columns > indentStack[indentStack.count - 1] {
            indentStack.append(columns)
        }
        return min(indentStack.count - 1, 4)
    }

    /// Private-use sentinel paired with a space to satisfy CommonMark flanking delimiter rules around CJK/Korean
    /// particles without leaving any visible space or invisible character in the rendered `AttributedString`.
    private static let inlineDelimiterSentinel: Character = "\u{E000}"

    private static func findClosingBacktickRun(
        in chars: [Character],
        after openEnd: Int,
        length: Int,
        unmatchedLengths: inout Set<Int>
    ) -> Int? {
        if unmatchedLengths.contains(length) {
            return nil
        }
        var j = openEnd
        while j < chars.count {
            if chars[j] == "`" {
                var run = 0
                while j + run < chars.count, chars[j + run] == "`" {
                    run += 1
                }
                if run == length {
                    return j + run
                }
                j += run
                continue
            }
            j += 1
        }
        unmatchedLengths.insert(length)
        return nil
    }

    private static func isCmarkPunctuation(_ char: Character) -> Bool {
        guard let scalar = char.unicodeScalars.first else { return false }
        let v = scalar.value
        if (v >= 0x21 && v <= 0x2F) || (v >= 0x3A && v <= 0x40)
            || (v >= 0x5B && v <= 0x60) || (v >= 0x7B && v <= 0x7E) {
            return true
        }
        switch scalar.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
             .initialPunctuation, .finalPunctuation, .otherPunctuation:
            return true
        default:
            return false
        }
    }

    private static func isCmarkPunctuationOrSymbol(_ char: Character) -> Bool {
        if isCmarkPunctuation(char) { return true }
        guard let scalar = char.unicodeScalars.first else { return false }
        switch scalar.properties.generalCategory {
        case .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
            return true
        default:
            return false
        }
    }

    private static func isASCIIAlphanumeric(_ char: Character) -> Bool {
        char.isASCII && (char.isLetter || char.isNumber)
    }

    private static func matchesPrefix(_ prefix: [Character], in chars: [Character], at index: Int) -> Bool {
        guard index + prefix.count <= chars.count else { return false }
        for offset in 0..<prefix.count {
            if chars[index + offset] != prefix[offset] { return false }
        }
        return true
    }

    private static let httpSchemePrefix = Array("http://")
    private static let httpsSchemePrefix = Array("https://")
    private static let fileSchemePrefix = Array("file://")

    /// Advances past a bare URL (`http://`, `https://`, `file://`) so inline delimiter rewrites do not mangle URLs.
    private static func bareURLRangeEnd(in chars: [Character], at index: Int) -> Int? {
        guard matchesPrefix(httpsSchemePrefix, in: chars, at: index)
            || matchesPrefix(httpSchemePrefix, in: chars, at: index)
            || matchesPrefix(fileSchemePrefix, in: chars, at: index) else {
            return nil
        }
        var j = index
        while j < chars.count {
            let ch = chars[j]
            if ch.isWhitespace || ch == ")" || ch == "]" || ch == ">" || ch == "\"" || ch == "'" {
                break
            }
            j += 1
        }
        return j > index ? j : nil
    }

    /// Advances past the `(destination)` portion of a Markdown link `](...)` on the same line.
    private static func linkDestinationEnd(in chars: [Character], afterRightBracket index: Int) -> Int? {
        guard index + 1 < chars.count, chars[index] == "]", chars[index + 1] == "(" else { return nil }
        var j = index + 2
        var parenDepth = 1
        while j < chars.count, chars[j] != "\n" {
            if chars[j] == "\\", j + 1 < chars.count {
                j += 2
                continue
            }
            if chars[j] == "(" {
                parenDepth += 1
            } else if chars[j] == ")" {
                parenDepth -= 1
                if parenDepth == 0 {
                    return j + 1
                }
            }
            j += 1
        }
        return nil
    }

    /// Precomputes sorted indices of non-code, non-escaped exact `**` runs on the line starting at `lineStart`,
    /// enabling O(log K) remaining-count checks instead of O(N) rescans per loose bold candidate.
    private static func doubleStarPositionsOnLine(
        in chars: [Character],
        from lineStart: Int,
        unmatchedBackticks: inout Set<Int>
    ) -> [Int] {
        var positions: [Int] = []
        var j = lineStart
        while j < chars.count, chars[j] != "\n" {
            if chars[j] == "\\", j + 1 < chars.count {
                j += 2
                continue
            }
            if chars[j] == "`" {
                var run = 0
                while j + run < chars.count, chars[j + run] == "`" { run += 1 }
                if let closeEnd = findClosingBacktickRun(in: chars, after: j + run, length: run, unmatchedLengths: &unmatchedBackticks) {
                    j = closeEnd
                } else {
                    j += run
                }
                continue
            }
            if let linkEnd = linkDestinationEnd(in: chars, afterRightBracket: j) {
                j = linkEnd
                continue
            }
            if chars[j] == "*" {
                var run = 0
                while j + run < chars.count, chars[j + run] == "*" { run += 1 }
                if run == 2 {
                    positions.append(j)
                }
                j += run
                continue
            }
            j += 1
        }
        return positions
    }

    private static func countAtOrAfter(_ target: Int, in sortedPositions: [Int]) -> Int {
        var low = 0
        var high = sortedPositions.count
        while low < high {
            let mid = (low + high) / 2
            if sortedPositions[mid] < target {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return sortedPositions.count - low
    }

    /// Trims accidental inner spaces in `** text **` spans (outside code spans) so CommonMark parses them
    /// as bold instead of rendering literal asterisks, while preserving spaces between adjacent `**A** text **B**` spans.
    private static func normalizeLooseBoldSpaces(_ raw: String) -> String {
        guard raw.contains("**") else { return raw }
        let chars = Array(raw)
        var out = ""
        out.reserveCapacity(raw.count)
        var inBold = false
        var unmatchedBackticks = Set<Int>()
        var cachedLineStart = -1
        var cachedDoubleStars: [Int] = []
        var currentLineStart = 0
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "\n" {
                if i + 1 < chars.count, chars[i + 1] == "\n" {
                    inBold = false
                }
                out.append(c)
                i += 1
                currentLineStart = i
                continue
            }
            if c == "\\", i + 1 < chars.count {
                out.append(c)
                out.append(chars[i + 1])
                i += 2
                continue
            }
            if c == "`" {
                var run = 0
                while i + run < chars.count, chars[i + run] == "`" { run += 1 }
                if let closeEnd = findClosingBacktickRun(in: chars, after: i + run, length: run, unmatchedLengths: &unmatchedBackticks) {
                    out.append(contentsOf: chars[i..<closeEnd])
                    for k in i..<closeEnd where chars[k] == "\n" {
                        currentLineStart = k + 1
                    }
                    i = closeEnd
                } else {
                    out.append(contentsOf: chars[i..<(i + run)])
                    i += run
                }
                continue
            }
            if let linkEnd = linkDestinationEnd(in: chars, afterRightBracket: i) {
                out.append(contentsOf: chars[i..<linkEnd])
                i = linkEnd
                continue
            }
            if c == "*" {
                var run = 0
                while i + run < chars.count, chars[i + run] == "*" { run += 1 }
                if run == 2 {
                    let prev: Character? = i > 0 ? chars[i - 1] : nil
                    let next: Character? = i + 2 < chars.count ? chars[i + 2] : nil
                    if inBold {
                        if prev.map({ !$0.isWhitespace }) == true {
                            inBold = false
                        }
                        out.append("**")
                        i += 2
                        continue
                    }
                    // Detect standalone `** text **` when not closing an earlier bold span and not stealing
                    // the opener of a subsequent `**B**` span (verified via even remaining `**` parity).
                    if (prev == nil || prev?.isWhitespace == true), next == " " {
                        var j = i + 3
                        var foundClose: Int?
                        while j + 1 < chars.count, chars[j] != "\n" {
                            if chars[j] == "\\", j + 1 < chars.count {
                                j += 2
                                continue
                            }
                            if chars[j] == "`" {
                                var codeRun = 0
                                while j + codeRun < chars.count, chars[j + codeRun] == "`" { codeRun += 1 }
                                if let closeEnd = findClosingBacktickRun(in: chars, after: j + codeRun, length: codeRun, unmatchedLengths: &unmatchedBackticks) {
                                    j = closeEnd
                                    continue
                                }
                                j += codeRun
                                continue
                            }
                            if chars[j] == "|" {
                                break
                            }
                            if chars[j] == "*" {
                                var closeRun = 0
                                while j + closeRun < chars.count, chars[j + closeRun] == "*" { closeRun += 1 }
                                if closeRun == 2, j > i + 3, chars[j - 1] == " " {
                                    if cachedLineStart != currentLineStart {
                                        cachedLineStart = currentLineStart
                                        cachedDoubleStars = doubleStarPositionsOnLine(
                                            in: chars,
                                            from: currentLineStart,
                                            unmatchedBackticks: &unmatchedBackticks
                                        )
                                    }
                                    let remaining = countAtOrAfter(j + 2, in: cachedDoubleStars)
                                    if remaining % 2 == 0 {
                                        foundClose = j
                                    }
                                }
                                break
                            }
                            j += 1
                        }
                        if let closeIdx = foundClose {
                            let inner = String(chars[(i + 2)..<closeIdx]).trimmingCharacters(in: .whitespaces)
                            if !inner.isEmpty {
                                out.append("**")
                                out.append(inner)
                                out.append("**")
                                i = closeIdx + 2
                                continue
                            }
                        }
                    } else if next.map({ !$0.isWhitespace }) == true {
                        inBold = true
                    }
                    out.append("**")
                    i += 2
                    continue
                }
                out.append(contentsOf: chars[i..<(i + run)])
                i += run
                continue
            }
            out.append(c)
            i += 1
        }
        return out
    }

    /// Inserts temporary sentinel spaces around `*`/`**`/`***`, `~~`, and `__` delimiters when punctuation,
    /// symbols, or intraword boundaries meet CJK/Korean text (for example `**Linear 기록(GTM-203, GTM-207)**을`,
    /// `**`gemini-4-hydrogen` (`thinking: medium`)**으로`, `✅**(중요)**`, `~~`old_fn`~~을`, or `__굵게(괄호)__을`),
    /// where CommonMark/GFM flanking rules would otherwise leave literal markers unrendered.
    /// Call `stripInlineSentinels(from:)` after parsing.
    public static func normalizeInlineEmphasis(_ raw: String) -> String {
        guard raw.contains("*") || raw.contains("~") || raw.contains("_") else { return raw }
        let input = raw.contains("**") ? normalizeLooseBoldSpaces(raw) : raw

        let chars = Array(input)
        var starStack: [(length: Int, start: Int, end: Int)] = []
        var tildeStack: [(start: Int, end: Int)] = []
        var underscoreStack: [(start: Int, end: Int)] = []
        var insertions: [(index: Int, text: String)] = []
        var unmatchedBackticks = Set<Int>()

        func appendInsertion(at index: Int, text: String) {
            insertions.append((index, text))
        }

        func recordFlankingSentinelIfNeeded(openerStart: Int, openerEnd: Int, closeStart: Int, closeEnd: Int) {
            guard openerEnd < closeStart else { return }
            let prevBeforeOpen: Character? = openerStart > 0 ? chars[openerStart - 1] : nil
            let charAfterOpen: Character? = openerEnd < chars.count ? chars[openerEnd] : nil
            if let before = prevBeforeOpen, let after = charAfterOpen,
               !before.isWhitespace, !isCmarkPunctuation(before),
               isCmarkPunctuationOrSymbol(after) {
                appendInsertion(at: openerStart, text: "\(inlineDelimiterSentinel) ")
            }

            let beforeClose: Character? = closeStart > 0 ? chars[closeStart - 1] : nil
            let afterClose: Character? = closeEnd < chars.count ? chars[closeEnd] : nil
            if let beforeClose, let afterClose,
               isCmarkPunctuationOrSymbol(beforeClose),
               !afterClose.isWhitespace, !isCmarkPunctuation(afterClose) {
                appendInsertion(at: closeEnd, text: " \(inlineDelimiterSentinel)")
            }
        }

        func recordUnderscoreSentinelIfNeeded(openerStart: Int, openerEnd: Int, closeStart: Int, closeEnd: Int) {
            guard openerEnd < closeStart else { return }
            let prevBeforeOpen: Character? = openerStart > 0 ? chars[openerStart - 1] : nil
            if let before = prevBeforeOpen,
               !before.isWhitespace, !isCmarkPunctuation(before), !isASCIIAlphanumeric(before) {
                appendInsertion(at: openerStart, text: "\(inlineDelimiterSentinel) ")
            }

            let afterClose: Character? = closeEnd < chars.count ? chars[closeEnd] : nil
            if let afterClose,
               !afterClose.isWhitespace, !isCmarkPunctuation(afterClose), !isASCIIAlphanumeric(afterClose) {
                appendInsertion(at: closeEnd, text: " \(inlineDelimiterSentinel)")
            }
        }

        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "\n", i + 1 < chars.count, chars[i + 1] == "\n" {
                starStack.removeAll()
                tildeStack.removeAll()
                underscoreStack.removeAll()
                i += 2
                continue
            }
            if c == "\\", i + 1 < chars.count {
                i += 2
                continue
            }
            if c == "`" {
                var run = 0
                while i + run < chars.count, chars[i + run] == "`" {
                    run += 1
                }
                if let closeEnd = findClosingBacktickRun(in: chars, after: i + run, length: run, unmatchedLengths: &unmatchedBackticks) {
                    i = closeEnd
                } else {
                    i += run
                }
                continue
            }
            if let linkEnd = linkDestinationEnd(in: chars, afterRightBracket: i) {
                i = linkEnd
                continue
            }
            if let urlEnd = bareURLRangeEnd(in: chars, at: i) {
                i = urlEnd
                continue
            }
            if c == "*" {
                var run = 0
                while i + run < chars.count, chars[i + run] == "*" {
                    run += 1
                }
                if run >= 1, run <= 3 {
                    let prev: Character? = i > 0 ? chars[i - 1] : nil
                    let next: Character? = i + run < chars.count ? chars[i + run] : nil
                    let canClose = prev.map { !$0.isWhitespace } == true
                    let canOpen = next.map { !$0.isWhitespace } == true

                    if canClose, let matchIdx = starStack.lastIndex(where: { $0.length == run }) {
                        let opener = starStack.remove(at: matchIdx)
                        recordFlankingSentinelIfNeeded(openerStart: opener.start, openerEnd: opener.end, closeStart: i, closeEnd: i + run)
                    } else if canClose, run == 3, starStack.count >= 2,
                              starStack[starStack.count - 1].length + starStack[starStack.count - 2].length == 3 {
                        // Closing `***` for nested `**... *...***` or `*... **...***`.
                        let innerOpener = starStack.removeLast()
                        let outerOpener = starStack.removeLast()
                        recordFlankingSentinelIfNeeded(openerStart: innerOpener.start, openerEnd: innerOpener.end, closeStart: i, closeEnd: i + run)
                        recordFlankingSentinelIfNeeded(openerStart: outerOpener.start, openerEnd: outerOpener.end, closeStart: i, closeEnd: i + run)
                    } else if canClose, run < 3, let tripleIdx = starStack.lastIndex(where: { $0.length == 3 }) {
                        // Partial close of `***` with `**` or `*`: leave the remaining delimiter open.
                        let opener = starStack[tripleIdx]
                        starStack[tripleIdx] = (length: 3 - run, start: opener.start, end: opener.start + (3 - run))
                        recordFlankingSentinelIfNeeded(openerStart: opener.start, openerEnd: opener.end, closeStart: i, closeEnd: i + run)
                    } else if canOpen {
                        starStack.append((length: run, start: i, end: i + run))
                    }
                }
                i += run
                continue
            }
            if c == "~" {
                var run = 0
                while i + run < chars.count, chars[i + run] == "~" {
                    run += 1
                }
                if run == 2 {
                    let prev: Character? = i > 0 ? chars[i - 1] : nil
                    let next: Character? = i + 2 < chars.count ? chars[i + 2] : nil
                    let canClose = prev.map { !$0.isWhitespace } == true
                    let canOpen = next.map { !$0.isWhitespace } == true
                    if canClose, let opener = tildeStack.popLast() {
                        recordFlankingSentinelIfNeeded(openerStart: opener.start, openerEnd: opener.end, closeStart: i, closeEnd: i + 2)
                    } else if canOpen {
                        tildeStack.append((start: i, end: i + 2))
                    }
                }
                i += run
                continue
            }
            if c == "_" {
                var run = 0
                while i + run < chars.count, chars[i + run] == "_" {
                    run += 1
                }
                if run == 2 {
                    let prev: Character? = i > 0 ? chars[i - 1] : nil
                    let next: Character? = i + 2 < chars.count ? chars[i + 2] : nil
                    let canClose = prev.map { !$0.isWhitespace } == true
                        && next.map { !isASCIIAlphanumeric($0) } ?? true
                    let canOpen = next.map { !$0.isWhitespace } == true
                        && prev.map { !isASCIIAlphanumeric($0) } ?? true
                    if canClose, let opener = underscoreStack.popLast() {
                        recordUnderscoreSentinelIfNeeded(openerStart: opener.start, openerEnd: opener.end, closeStart: i, closeEnd: i + 2)
                    } else if canOpen {
                        underscoreStack.append((start: i, end: i + 2))
                    }
                }
                i += run
                continue
            }
            i += 1
        }

        guard !insertions.isEmpty else { return input }
        insertions.sort { lhs, rhs in
            if lhs.index != rhs.index { return lhs.index < rhs.index }
            return lhs.text < rhs.text
        }

        var out = ""
        out.reserveCapacity(input.count + insertions.count * 2)
        var cursor = 0
        var lastIndex = -1
        var lastText = ""
        for ins in insertions {
            if ins.index == lastIndex && ins.text == lastText { continue }
            lastIndex = ins.index
            lastText = ins.text
            if cursor < ins.index {
                out.append(contentsOf: chars[cursor..<ins.index])
                cursor = ins.index
            }
            out.append(ins.text)
        }
        if cursor < chars.count {
            out.append(contentsOf: chars[cursor..<chars.count])
        }
        return out
    }

    /// Escapes standalone single tildes (`~`) and digit-bounded double tildes (`1~~2`) outside balanced backtick
    /// code spans and bare URLs so Foundation's GFM parser does not misread range/approximation notation like
    /// `2~5~` or `~70~80ms` as strikethrough, while preserving intentional `~~strike~~`.
    public static func escapeSingleTildeStrikethrough(_ raw: String) -> String {
        guard raw.contains("~") else { return raw }

        let chars = Array(raw)
        var out = ""
        out.reserveCapacity(raw.count + 4)
        var unmatchedBackticks = Set<Int>()

        var i = 0
        while i < chars.count {
            let c = chars[i]

            if c == "`" {
                var run = 0
                while i + run < chars.count, chars[i + run] == "`" {
                    run += 1
                }
                if let closeEnd = findClosingBacktickRun(in: chars, after: i + run, length: run, unmatchedLengths: &unmatchedBackticks) {
                    out.append(contentsOf: chars[i..<closeEnd])
                    i = closeEnd
                } else {
                    for _ in 0..<run { out.append("`") }
                    i += run
                }
                continue
            }

            if let linkEnd = linkDestinationEnd(in: chars, afterRightBracket: i) {
                out.append(contentsOf: chars[i..<linkEnd])
                i = linkEnd
                continue
            }

            if let urlEnd = bareURLRangeEnd(in: chars, at: i) {
                out.append(contentsOf: chars[i..<urlEnd])
                i = urlEnd
                continue
            }

            // Preserve existing backslash escapes such as `\~` or `\`` verbatim.
            if c == "\\", i + 1 < chars.count {
                out.append(c)
                out.append(chars[i + 1])
                i += 2
                continue
            }

            if c == "~" {
                var run = 0
                while i + run < chars.count, chars[i + run] == "~" {
                    run += 1
                }
                if run == 1 {
                    out.append("\\~")
                } else if run == 2,
                          i > 0, i + run < chars.count,
                          chars[i - 1].isASCII, chars[i - 1].isNumber,
                          chars[i + run].isASCII, chars[i + run].isNumber {
                    out.append("\\~\\~")
                } else {
                    for _ in 0..<run { out.append("~") }
                }
                i += run
                continue
            }

            out.append(c)
            i += 1
        }
        return out
    }

    /// Prepares inline Markdown for Foundation's `AttributedString(markdown:)`.
    public static func prepareInlineMarkdown(_ raw: String) -> String {
        normalizeInlineEmphasis(escapeSingleTildeStrikethrough(raw))
    }

    /// Removes temporary flanking-delimiter sentinels inserted by `normalizeInlineEmphasis` in linear time.
    public static func stripInlineSentinels(from attributed: inout AttributedString) {
        let tokens = ["\(inlineDelimiterSentinel) ", " \(inlineDelimiterSentinel)", "\(inlineDelimiterSentinel)"]
        for token in tokens {
            var ranges: [Range<AttributedString.Index>] = []
            var searchStart = attributed.startIndex
            while searchStart < attributed.endIndex,
                  let range = attributed[searchStart..<attributed.endIndex].range(of: token) {
                ranges.append(range)
                searchStart = range.upperBound
            }
            guard !ranges.isEmpty else { continue }
            for range in ranges.reversed() {
                attributed.removeSubrange(range)
            }
        }
    }

    private final class InlineAttributedStringCache: @unchecked Sendable {
        static let shared = InlineAttributedStringCache()

        private struct Slot {
            let key: ByteExactKey
            var value: AttributedString?
            var referenced: Bool
        }

        private let lock = NSLock()
        private var indexByKey: [ByteExactKey: Int] = [:]
        private var slots: [Slot] = []
        private var clockHand: Int = 0
        private let maxEntries = 2_048
        private let maxCachedBytes = 16 * 1024

        func get(_ raw: String) -> (hit: Bool, value: AttributedString?) {
            guard raw.utf8.count <= maxCachedBytes else { return (false, nil) }
            let key = ByteExactKey(raw, maxExactBytes: maxCachedBytes)
            lock.lock()
            defer { lock.unlock() }
            guard let idx = indexByKey[key] else { return (false, nil) }
            slots[idx].referenced = true
            return (true, slots[idx].value)
        }

        func set(_ raw: String, value: AttributedString?) {
            guard raw.utf8.count <= maxCachedBytes else { return }
            let key = ByteExactKey(raw, maxExactBytes: maxCachedBytes)
            lock.lock()
            defer { lock.unlock() }
            if let existing = indexByKey[key] {
                slots[existing].value = value
                slots[existing].referenced = true
                return
            }
            if slots.count < maxEntries {
                let idx = slots.count
                slots.append(Slot(key: key, value: value, referenced: true))
                indexByKey[key] = idx
                return
            }
            // O(1) amortized Clock (Second-Chance) eviction — avoids O(N log N) sorting under lock.
            while true {
                if slots[clockHand].referenced {
                    slots[clockHand].referenced = false
                    clockHand += 1
                    if clockHand == maxEntries { clockHand = 0 }
                } else {
                    let victimKey = slots[clockHand].key
                    indexByKey.removeValue(forKey: victimKey)
                    slots[clockHand] = Slot(key: key, value: value, referenced: true)
                    indexByKey[key] = clockHand
                    clockHand += 1
                    if clockHand == maxEntries { clockHand = 0 }
                    break
                }
            }
        }

        func clear() {
            lock.lock()
            indexByKey.removeAll(keepingCapacity: false)
            slots.removeAll(keepingCapacity: false)
            clockHand = 0
            lock.unlock()
        }
    }

    /// Clears the shared inline Markdown parse cache (e.g. under iOS memory pressure).
    public static func clearInlineCache() {
        InlineAttributedStringCache.shared.clear()
    }

    /// Parses inline Markdown into an `AttributedString` with Korean/CJK flanking-emphasis support and
    /// range-safe tilde handling. Results are shared across prewarm, selectable views, find, and quote lookup.
    public static func parseInlineAttributedString(_ raw: String) -> AttributedString? {
        let cached = InlineAttributedStringCache.shared.get(raw)
        if cached.hit {
            return cached.value
        }
        let prepared = prepareInlineMarkdown(raw)
        let parsed: AttributedString?
        if var attributed = try? AttributedString(
            markdown: prepared,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            if prepared.contains(inlineDelimiterSentinel) {
                stripInlineSentinels(from: &attributed)
            }
            parsed = attributed
        } else {
            parsed = nil
        }
        InlineAttributedStringCache.shared.set(raw, value: parsed)
        return parsed
    }

    /// Minimum readable width per table column before switching to horizontal scrolling.
    public static func tableColumnMinimumWidth(columnCount: Int) -> Double {
        guard columnCount > 0 else { return 0 }
        return columnCount >= 4 ? 128 : 112
    }

    /// Minimum total table width required before horizontal scrolling kicks in.
    public static func tableMinimumWidth(columnCount: Int) -> Double {
        guard columnCount > 0 else { return 0 }
        return Double(columnCount) * tableColumnMinimumWidth(columnCount: columnCount)
    }

    /// The narrowest a table column holding pictures gets before the table shows its rows as cards instead.
    public static let tableImageColumnMinimumWidth: Double = 200

    /// Whether a table with pictures shows each row as a card of labeled cells, one under the other, because its
    /// columns would squeeze the pictures below a readable size, as on an iPhone. Text tables keep their columns.
    public static func tableStacksRows(columnCount: Int, hasImages: Bool, availableWidth: Double) -> Bool {
        guard hasImages, columnCount > 1, availableWidth > 0 else { return false }
        return availableWidth / Double(columnCount) < tableImageColumnMinimumWidth
    }

    /// Whether a table needs horizontal scrolling inside `availableWidth`.
    public static func tableNeedsHorizontalScroll(columnCount: Int, availableWidth: Double) -> Bool {
        guard availableWidth > 0, columnCount > 0 else { return false }
        return tableMinimumWidth(columnCount: columnCount) > availableWidth + 1
    }

    /// Precomputed horizontal-scroll metrics for a fenced code block so views can decide wrapping/scrolling
    /// in O(1) without rescanning every Unicode scalar on each SwiftUI body pass.
    public struct CodeBlockMetrics: Equatable, Sendable {
        public let lineCount: Int
        public let maxColumns: Double

        public init(lineCount: Int, maxColumns: Double) {
            self.lineCount = lineCount
            self.maxColumns = maxColumns
        }
    }

    public static func codeBlockMetrics(code: String) -> CodeBlockMetrics {
        guard !code.isEmpty else { return CodeBlockMetrics(lineCount: 0, maxColumns: 0) }
        var lineCount = 1
        var currentColumns: Double = 0
        var maxColumns: Double = 0
        for scalar in code.unicodeScalars {
            switch scalar.value {
            case 0x0A: // '\n'
                if currentColumns > maxColumns {
                    maxColumns = currentColumns
                }
                currentColumns = 0
                lineCount += 1
            case 0x0D: // '\r'
                continue
            case 0x09: // '\t'
                let colInt = Int(currentColumns.rounded(.down))
                let rem = colInt % 4
                currentColumns += Double(rem == 0 ? 4 : 4 - rem)
            case 0x00..<0x80:
                currentColumns += 1.0
            case 0x1100...0x10FFFF:
                currentColumns += 1.9
            default:
                currentColumns += 1.1
            }
        }
        if currentColumns > maxColumns {
            maxColumns = currentColumns
        }
        return CodeBlockMetrics(lineCount: lineCount, maxColumns: maxColumns)
    }

    public static func codeBlockNeedsHorizontalScroll(
        metrics: CodeBlockMetrics,
        fontSize: Double = 12,
        availableWidth: Double
    ) -> Bool {
        guard availableWidth > 0, metrics.maxColumns > 0, fontSize > 0 else { return false }
        let horizontalPadding = 24.0
        let numbered = metrics.lineCount >= 3
        let gutterWidth = numbered
            ? (Double(String(metrics.lineCount).count) * fontSize * 0.62 + 2.0 + 12.0)
            : 0.0
        let charAdvance = fontSize * 0.64
        let safetyMargin = 16.0
        let estimatedWidth = horizontalPadding + gutterWidth + metrics.maxColumns * charAdvance + safetyMargin
        return estimatedWidth > availableWidth
    }

    /// Estimates whether an unwrapped monospace fenced code block overflows `availableWidth` horizontally.
    /// Uses a conservative column width (accounting for tabs, wide CJK/emoji scalars, line-number gutter, and padding)
    /// so fitting blocks render directly without a nested horizontal `ScrollView` while overflowing lines never clip.
    public static func codeBlockNeedsHorizontalScroll(
        code: String,
        fontSize: Double = 12,
        availableWidth: Double
    ) -> Bool {
        guard availableWidth > 0, !code.isEmpty, fontSize > 0 else { return false }
        return codeBlockNeedsHorizontalScroll(
            metrics: codeBlockMetrics(code: code),
            fontSize: fontSize,
            availableWidth: availableWidth
        )
    }

    /// Resolved outer dimensions for a horizontal-only scroll container hosting an unwrapped code block or wide table.
    public struct HorizontalScrollContainerSize: Equatable, Sendable {
        public let width: Double
        public let height: Double

        public init(width: Double, height: Double) {
            self.width = width
            self.height = height
        }
    }

    /// Computes the outer frame size of a horizontal-only scroll container given the parent's width proposal and the
    /// hosted content's ideal size. Reserves space for a legacy horizontal scroller only when one is actually shown so
    /// the last code line or table row is never clipped.
    public static func horizontalScrollContainerSize(
        proposedWidth: Double?,
        idealWidth: Double,
        idealHeight: Double,
        legacyHorizontalScrollerHeight: Double = 0,
        autohidesScrollers: Bool = true
    ) -> HorizontalScrollContainerSize {
        let safeIdealWidth = idealWidth.isFinite ? max(0, idealWidth) : 0
        let safeIdealHeight = idealHeight.isFinite ? max(0, idealHeight) : 0
        let width: Double
        if let proposedWidth, proposedWidth.isFinite, proposedWidth >= 0 {
            width = proposedWidth
        } else {
            width = safeIdealWidth
        }
        let safeScrollerHeight = legacyHorizontalScrollerHeight.isFinite ? max(0, legacyHorizontalScrollerHeight) : 0
        let reservesLegacyScroller = safeIdealHeight > 0
            && safeScrollerHeight > 0
            && (!autohidesScrollers || safeIdealWidth > width + 0.5)
        let height = safeIdealHeight + (reservesLegacyScroller ? safeScrollerHeight : 0)
        return HorizontalScrollContainerSize(width: width, height: height)
    }

    /// Whether a fenced code block's info string declares a Mermaid diagram (matching its first whitespace token).
    public static func isMermaidLanguage(_ language: String?) -> Bool {
        guard let firstToken = language?.split(whereSeparator: \.isWhitespace).first else {
            return false
        }
        return firstToken.lowercased() == "mermaid"
    }

    /// Whether a fenced code block's info string declares a block math equation (`math` or `katex`).
    public static func isMathLanguage(_ language: String?) -> Bool {
        guard let firstToken = language?.split(whereSeparator: \.isWhitespace).first else {
            return false
        }
        let lower = firstToken.lowercased()
        return lower == "math" || lower == "katex"
    }

    /// Encodes a single string as a 1-element JSON array literal safe to inline inside an HTML `<script>` element.
    public static func encodeJavaScriptStringLiteralArray(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let raw = String(data: data, encoding: .utf8) else {
            return "[\"\"]"
        }
        return raw
            .replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: ">", with: "\\u003e")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }
}
