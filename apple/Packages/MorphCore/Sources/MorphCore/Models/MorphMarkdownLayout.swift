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

        public static var bullet: BlockKind { .bullet(depth: 0) }
        public static var task: BlockKind { .task(depth: 0) }
        public static var numbered: BlockKind { .numbered(depth: 0) }

        public var isList: Bool {
            listDepth != nil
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
            case 1: return 20
            case 2: return 18
            case 3: return 16
            default: return 14
            }

        case .paragraph(let isStandaloneEmphasis) where isStandaloneEmphasis:
            if case .heading = previous {
                return 6
            }
            return 14

        default:
            break
        }

        if case .heading(let prevLevel) = previous {
            return prevLevel >= 4 ? 5 : 6
        }

        if case .paragraph(let wasEmphasis) = previous, wasEmphasis {
            return current.isList ? 5 : 4
        }

        if let prevDepth = previous.listDepth, let currDepth = current.listDepth {
            if currDepth > prevDepth {
                return 4
            }
            if currDepth < prevDepth {
                return 7
            }
            return currDepth > 0 ? 4 : 5
        }

        switch current {
        case .rule:
            return 12
        case .code, .table, .quote, .images:
            return 11
        case .paragraph, .bullet, .task, .numbered, .heading:
            return 11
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
        let compact = trimmed.filter { $0 != " " && $0 != "\t" }
        guard compact.count >= 3, let first = compact.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return compact.allSatisfy { $0 == first }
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

    private static func findClosingBacktickRun(in chars: [Character], after openEnd: Int, length: Int) -> Int? {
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

    /// Counts non-code, non-escaped exact `**` runs remaining on the current line starting at `start`.
    private static func remainingDoubleStarCountOnLine(in chars: [Character], from start: Int) -> Int {
        var count = 0
        var j = start
        while j < chars.count, chars[j] != "\n" {
            if chars[j] == "\\", j + 1 < chars.count {
                j += 2
                continue
            }
            if chars[j] == "`" {
                var run = 0
                while j + run < chars.count, chars[j + run] == "`" { run += 1 }
                if let closeEnd = findClosingBacktickRun(in: chars, after: j + run, length: run) {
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
                    count += 1
                }
                j += run
                continue
            }
            j += 1
        }
        return count
    }

    /// Trims accidental inner spaces in `** text **` spans (outside code spans) so CommonMark parses them
    /// as bold instead of rendering literal asterisks, while preserving spaces between adjacent `**A** text **B**` spans.
    private static func normalizeLooseBoldSpaces(_ raw: String) -> String {
        guard raw.contains("**") else { return raw }
        let chars = Array(raw)
        var out = ""
        out.reserveCapacity(raw.count)
        var inBold = false
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "\n" {
                if i + 1 < chars.count, chars[i + 1] == "\n" {
                    inBold = false
                }
                out.append(c)
                i += 1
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
                if let closeEnd = findClosingBacktickRun(in: chars, after: i + run, length: run) {
                    out.append(contentsOf: chars[i..<closeEnd])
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
                                if let closeEnd = findClosingBacktickRun(in: chars, after: j + codeRun, length: codeRun) {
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
                                    let remaining = remainingDoubleStarCountOnLine(in: chars, from: j + 2)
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

        func appendInsertion(at index: Int, text: String) {
            if !insertions.contains(where: { $0.index == index && $0.text == text }) {
                insertions.append((index, text))
            }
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
                if let closeEnd = findClosingBacktickRun(in: chars, after: i + run, length: run) {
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
        insertions.sort { $0.index < $1.index }

        var out = ""
        out.reserveCapacity(input.count + insertions.count * 2)
        var cursor = 0
        for ins in insertions {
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

        var i = 0
        while i < chars.count {
            let c = chars[i]

            if c == "`" {
                var run = 0
                while i + run < chars.count, chars[i + run] == "`" {
                    run += 1
                }
                if let closeEnd = findClosingBacktickRun(in: chars, after: i + run, length: run) {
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

    /// Removes temporary flanking-delimiter sentinels inserted by `normalizeInlineEmphasis`.
    public static func stripInlineSentinels(from attributed: inout AttributedString) {
        let tokens = ["\(inlineDelimiterSentinel) ", " \(inlineDelimiterSentinel)", "\(inlineDelimiterSentinel)"]
        for token in tokens {
            while let range = attributed.range(of: token) {
                attributed.removeSubrange(range)
            }
        }
    }

    /// Parses inline Markdown into an `AttributedString` with Korean/CJK flanking-emphasis support and
    /// range-safe tilde handling.
    public static func parseInlineAttributedString(_ raw: String) -> AttributedString? {
        let prepared = prepareInlineMarkdown(raw)
        guard var attributed = try? AttributedString(
            markdown: prepared,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else {
            return nil
        }
        if prepared.contains(inlineDelimiterSentinel) {
            stripInlineSentinels(from: &attributed)
        }
        return attributed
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
}
