import Foundation

/// An inline image parsed from Markdown (`![alt](src)` or `<img ...>`).
public struct MorphMarkdownInlineImage: Hashable, Sendable {
    public let alt: String
    public let source: String

    public init(alt: String, source: String) {
        self.alt = alt
        self.source = source
    }
}

/// One segment produced by splitting embedded images out of a line of Markdown text.
public struct MorphMarkdownEmbeddedSegment: Hashable, Sendable {
    public let isImage: Bool
    public let alt: String
    public let value: String

    public init(isImage: Bool, alt: String, value: String) {
        self.isImage = isImage
        self.alt = alt
        self.value = value
    }
}

/// A Markdown heading extracted from a document for outline / Table of Contents and `#anchor` scrolling.
public struct MorphMarkdownHeading: Identifiable, Equatable, Sendable {
    public let id: String
    public let level: Int
    public let text: String
    public let slug: String
    public let blockIndex: Int

    public init(id: String, level: Int, text: String, slug: String, blockIndex: Int) {
        self.id = id
        self.level = level
        self.text = text
        self.slug = slug
        self.blockIndex = blockIndex
    }
}

/// Block-level AST node shared by `MorphMarkdownText`, `MorphSelectableMarkdown`, and `CodeThreadFind`.
public enum MorphMarkdownBlock: Identifiable, Hashable, Sendable {
    case heading(id: Int, level: Int, text: String)
    case bullet(id: Int, depth: Int, text: String)
    case task(id: Int, depth: Int, checked: Bool, text: String)
    case numbered(id: Int, depth: Int, marker: String, text: String)
    case quote(id: Int, text: String)
    case code(id: Int, language: String?, text: String, isClosed: Bool)
    /// Images that follow one another. They share a line while they fit.
    case images(id: Int, items: [MorphMarkdownInlineImage])
    case rule(id: Int)
    case table(id: Int, headers: [String], rows: [[String]])
    case math(id: Int, text: String, isClosed: Bool)
    case paragraph(id: Int, text: String)

    public var id: Int {
        switch self {
        case .heading(let id, _, _), .bullet(let id, _, _), .task(let id, _, _, _), .numbered(let id, _, _, _), .quote(let id, _),
             .code(let id, _, _, _), .images(let id, _), .rule(let id), .table(let id, _, _), .math(let id, _, _), .paragraph(let id, _):
            return id
        }
    }

    public var layoutKind: MorphMarkdownLayout.BlockKind {
        switch self {
        case .heading(_, let level, _):
            return .heading(level)
        case .paragraph(_, let text):
            return .paragraph(isStandaloneEmphasis: MorphMarkdownLayout.isStandaloneEmphasisParagraph(text))
        case .bullet(_, let depth, _):
            return .bullet(depth: depth)
        case .task(_, let depth, _, _):
            return .task(depth: depth)
        case .numbered(_, let depth, _, _):
            return .numbered(depth: depth)
        case .quote:
            return .quote
        case .code:
            return .code
        case .images:
            return .images
        case .rule:
            return .rule
        case .table:
            return .table
        case .math:
            return .math
        }
    }
}

/// A run of prose blocks drawn as one selectable text view on macOS, or a block that stays its own SwiftUI view.
public struct MorphMarkdownSelectableSegment: Identifiable, Hashable, Sendable {
    public enum Content: Hashable, Sendable {
        case text([MorphMarkdownBlock])
        case block(MorphMarkdownBlock)
    }

    public let id: Int
    /// Space above the segment, the same gap the block it starts with gets in the one-view-per-block layout.
    public let topGap: Double
    public let content: Content

    public init(id: Int, topGap: Double, content: Content) {
        self.id = id
        self.topGap = topGap
        self.content = content
    }
}

/// Pure Foundation Markdown block parser and prose segmenter shared across UI renderers and in-thread Find.
public enum MorphMarkdownDocument {
    private static let imgSrcRegex = try? NSRegularExpression(
        pattern: #"\bsrc\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s>]+))"#,
        options: [.caseInsensitive]
    )
    private static let imgAltRegex = try? NSRegularExpression(
        pattern: #"\balt\s*=\s*(?:"([^"]*)"|'([^']*)')"#,
        options: [.caseInsensitive]
    )
    private static let embeddedImageRegex = try? NSRegularExpression(
        pattern: #"(?:!\[([^\]]*)\]\((<[^>]+>|[^)\s]+(?:\s+(?:"[^"]*"|'[^']*'))?)\)|<img\b[^>]*>)"#,
        options: [.caseInsensitive]
    )

    public static func containsInlineMarkdownSyntax(_ raw: String) -> Bool {
        for byte in raw.utf8 {
            switch byte {
            case 96, 42, 95, 126, 91, 60, 92, 64: // ` * _ ~ [ < \ @
                return true
            default:
                continue
            }
        }
        // Foundation's Markdown parser autolinks bare addresses, so they need the parse even without punctuation.
        return raw.contains("://") || raw.range(of: "www.", options: .caseInsensitive) != nil
    }

    /// Plain text as rendered to the reader after inline Markdown syntax (`**`, `` ` ``, `[label](url)`, etc.) is parsed.
    public static func visibleInlineText(_ raw: String) -> String {
        guard containsInlineMarkdownSyntax(raw),
              let parsed = MorphMarkdownLayout.parseInlineAttributedString(raw) else {
            return raw
        }
        return String(parsed.characters)
    }

    /// Zero-allocation UTF-8 pre-check for `![` or ASCII case-insensitive `<img`.
    internal static func containsImageMarker(_ text: String) -> Bool {
        let scan: (UnsafeBufferPointer<UInt8>) -> Bool = { buf in
            let n = buf.count
            guard n >= 2 else { return false }
            var i = 0
            while i < n {
                let b = buf[i]
                if b == 0x21 { // '!'
                    if i + 1 < n && buf[i + 1] == 0x5B { // '['
                        return true
                    }
                } else if b == 0x3C { // '<'
                    if i + 3 < n,
                       (buf[i + 1] | 0x20) == 0x69, // 'i'/'I'
                       (buf[i + 2] | 0x20) == 0x6D, // 'm'/'M'
                       (buf[i + 3] | 0x20) == 0x67 { // 'g'/'G'
                        return true
                    }
                }
                i += 1
            }
            return false
        }
        if let result = text.utf8.withContiguousStorageIfAvailable(scan) {
            return result
        }
        let utf8 = text.utf8
        var idx = utf8.startIndex
        let end = utf8.endIndex
        while idx < end {
            let b = utf8[idx]
            if b == 0x21 {
                let n1 = utf8.index(after: idx)
                if n1 < end && utf8[n1] == 0x5B { return true }
            } else if b == 0x3C {
                let n1 = utf8.index(after: idx)
                if n1 < end && (utf8[n1] | 0x20) == 0x69 {
                    let n2 = utf8.index(after: n1)
                    if n2 < end && (utf8[n2] | 0x20) == 0x6D {
                        let n3 = utf8.index(after: n2)
                        if n3 < end && (utf8[n3] | 0x20) == 0x67 {
                            return true
                        }
                    }
                }
            }
            idx = utf8.index(after: idx)
        }
        return false
    }

    public static func cellHasImage(_ text: String) -> Bool {
        guard containsImageMarker(text) else {
            return false
        }
        guard let regex = embeddedImageRegex else { return false }
        let ns = text as NSString
        guard regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) != nil else {
            return false
        }
        return splitEmbeddedImages(text).contains(where: \.isImage)
    }

    public static func standaloneImage(_ trimmed: String) -> (alt: String, source: String)? {
        let utf8 = trimmed.utf8
        guard let first = utf8.first else { return nil }
        if first == 0x21 { // '!'
            guard utf8.count >= 5,
                  utf8[utf8.index(after: utf8.startIndex)] == 0x5B, // '['
                  utf8[utf8.index(before: utf8.endIndex)] == 0x29 else { // ')'
                return nil
            }
            if let mid = trimmed.range(of: "](") {
                let alt = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<mid.lowerBound])
                let rawSrc = String(trimmed[mid.upperBound..<trimmed.index(before: trimmed.endIndex)])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let cleaned = stripImageTitle(rawSrc)
                if !cleaned.isEmpty {
                    return (alt, cleaned)
                }
            }
            return nil
        }
        if first == 0x3C { // '<'
            guard utf8.count >= 5,
                  utf8[utf8.index(before: utf8.endIndex)] == 0x3E else { // '>'
                return nil
            }
            let i1 = utf8.index(after: utf8.startIndex)
            let i2 = utf8.index(after: i1)
            let i3 = utf8.index(after: i2)
            guard (utf8[i1] | 0x20) == 0x69,
                  (utf8[i2] | 0x20) == 0x6D,
                  (utf8[i3] | 0x20) == 0x67 else {
                return nil
            }
            return parseHTMLImageTag(trimmed)
        }
        return nil
    }

    internal struct InlineCodeMask: Sendable {
        static let empty = InlineCodeMask(codeSpans: [], escapedStarts: [])

        let codeSpans: [Range<Int>]
        let escapedStarts: Set<Int>

        var isEmpty: Bool {
            codeSpans.isEmpty && escapedStarts.isEmpty
        }

        func ignores(_ range: NSRange) -> Bool {
            guard !isEmpty, range.length > 0 else { return false }
            let start = range.location
            if escapedStarts.contains(start) {
                return true
            }
            let last = start + range.length - 1
            return containsCodeSpan(at: start) || (last != start && containsCodeSpan(at: last))
        }

        private func containsCodeSpan(at utf16Offset: Int) -> Bool {
            var low = 0
            var high = codeSpans.count
            while low < high {
                let mid = low + (high - low) / 2
                let span = codeSpans[mid]
                if utf16Offset < span.lowerBound {
                    high = mid
                } else if utf16Offset >= span.upperBound {
                    low = mid + 1
                } else {
                    return true
                }
            }
            return false
        }
    }

    private static func isASCIIPunctuation(_ unit: UInt16) -> Bool {
        (unit >= 0x21 && unit <= 0x2F)
            || (unit >= 0x3A && unit <= 0x40)
            || (unit >= 0x5B && unit <= 0x60)
            || (unit >= 0x7B && unit <= 0x7E)
    }

    /// Computes UTF-16 ranges of CommonMark balanced inline code spans and backslash-escaped
    /// `!` / `<` markers so embedded image extraction ignores code examples and escaped syntax.
    internal static func inlineCodeMaskUTF16(in text: String) -> InlineCodeMask {
        var hasBacktickOrBackslash = false
        for byte in text.utf8 {
            if byte == 0x60 || byte == 0x5C {
                hasBacktickOrBackslash = true
                break
            }
        }
        guard hasBacktickOrBackslash else { return .empty }

        let units = Array(text.utf16)
        let n = units.count
        var codeSpans: [Range<Int>] = []
        var escapedStarts: Set<Int> = []
        var unmatchedLengths: Set<Int> = []

        var i = 0
        while i < n {
            let u = units[i]
            if u == 0x5C, i + 1 < n { // '\'
                let next = units[i + 1]
                if isASCIIPunctuation(next) {
                    if next == 0x21 || next == 0x3C { // '!' or '<'
                        escapedStarts.insert(i + 1)
                    }
                    i += 2
                    continue
                }
                i += 1
                continue
            }
            if u == 0x60 { // '`'
                var run = 0
                while i + run < n, units[i + run] == 0x60 {
                    run += 1
                }
                if !unmatchedLengths.contains(run) {
                    var j = i + run
                    var closeEnd: Int?
                    while j < n {
                        if units[j] == 0x60 {
                            var closeRun = 0
                            while j + closeRun < n, units[j + closeRun] == 0x60 {
                                closeRun += 1
                            }
                            if closeRun == run {
                                closeEnd = j + closeRun
                                break
                            }
                            j += closeRun
                            continue
                        }
                        j += 1
                    }
                    if let closeEnd {
                        codeSpans.append(i..<closeEnd)
                        i = closeEnd
                        continue
                    }
                    unmatchedLengths.insert(run)
                }
                i += run
                continue
            }
            i += 1
        }

        return InlineCodeMask(codeSpans: codeSpans, escapedStarts: escapedStarts)
    }

    /// Splits a Markdown document into non-fenced paragraph chunks so multi-line inline code scans
    /// never match fenced code blocks or cross blank-line paragraph boundaries.
    internal static func markdownProseChunks(_ markdown: String) -> [String] {
        var hasFenceOrEscapeOrBacktick = false
        for byte in markdown.utf8 {
            if byte == 0x60 || byte == 0x7E || byte == 0x5C {
                hasFenceOrEscapeOrBacktick = true
                break
            }
        }
        guard hasFenceOrEscapeOrBacktick else {
            return [markdown]
        }

        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var chunks: [String] = []
        var paragraph: [String] = []
        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            chunks.append(paragraph.joined(separator: "\n"))
            paragraph.removeAll(keepingCapacity: true)
        }

        var i = 0
        while i < lines.count {
            let rawLine = lines[i]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flushParagraph()
                let isTilde = trimmed.hasPrefix("~~~")
                let fenceChar: Character = isTilde ? "~" : "`"
                let fenceByte: UInt8 = isTilde ? 0x7E : 0x60
                let fenceLen = max(3, trimmed.prefix(while: { $0 == fenceChar }).count)
                i += 1
                while i < lines.count, !hasClosingFencePrefix(lines[i], fenceByte: fenceByte, count: fenceLen) {
                    i += 1
                }
                if i < lines.count {
                    i += 1
                }
                continue
            }
            if trimmed.isEmpty {
                flushParagraph()
                i += 1
                continue
            }
            paragraph.append(rawLine)
            i += 1
        }
        flushParagraph()
        return chunks
    }

    public static func splitEmbeddedImages(_ text: String) -> [MorphMarkdownEmbeddedSegment] {
        guard containsImageMarker(text) else {
            return [MorphMarkdownEmbeddedSegment(isImage: false, alt: "", value: text)]
        }
        guard let regex = embeddedImageRegex else {
            return [MorphMarkdownEmbeddedSegment(isImage: false, alt: "", value: text)]
        }
        let ns = text as NSString
        let rawMatches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !rawMatches.isEmpty else {
            return [MorphMarkdownEmbeddedSegment(isImage: false, alt: "", value: text)]
        }
        let codeMask = inlineCodeMaskUTF16(in: text)
        let matches = codeMask.isEmpty ? rawMatches : rawMatches.filter { !codeMask.ignores($0.range) }
        guard !matches.isEmpty else {
            return [MorphMarkdownEmbeddedSegment(isImage: false, alt: "", value: text)]
        }
        var segments: [MorphMarkdownEmbeddedSegment] = []
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                let prefix = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !prefix.isEmpty {
                    segments.append(MorphMarkdownEmbeddedSegment(isImage: false, alt: "", value: prefix))
                }
            }
            if m.numberOfRanges > 2 && m.range(at: 2).location != NSNotFound {
                let alt = m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)) : ""
                let src = stripImageTitle(ns.substring(with: m.range(at: 2)))
                if !src.isEmpty {
                    segments.append(MorphMarkdownEmbeddedSegment(isImage: true, alt: alt, value: src))
                }
            } else {
                let tag = ns.substring(with: m.range)
                if let parsed = parseHTMLImageTag(tag) {
                    segments.append(MorphMarkdownEmbeddedSegment(isImage: true, alt: parsed.alt, value: parsed.source))
                }
            }
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            let tail = ns.substring(from: cursor).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                segments.append(MorphMarkdownEmbeddedSegment(isImage: false, alt: "", value: tail))
            }
        }
        return segments
    }

    public static func startsBlock(_ trimmed: String) -> Bool {
        MorphMarkdownLayout.parseHeading(trimmed) != nil
            || MorphMarkdownLayout.isHorizontalRule(trimmed)
            || MorphMarkdownLayout.parseTaskMarker(trimmed) != nil
            || MorphMarkdownLayout.parseBulletMarker(trimmed) != nil
            || trimmed.hasPrefix(">") || trimmed.hasPrefix("|")
            || trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~")
            || isStandaloneMathBlockLine(trimmed)
            || standaloneImage(trimmed) != nil
            || MorphMarkdownLayout.parseNumberedMarker(trimmed) != nil
    }

    private static func isStandaloneMathBlockLine(_ trimmed: String) -> Bool {
        if trimmed == "$$" || trimmed == "\\[" {
            return true
        }
        if trimmed.hasPrefix("$$"), trimmed.hasSuffix("$$"), trimmed.count > 4 {
            let inner = trimmed.dropFirst(2).dropLast(2)
            return !inner.contains("$$") && !inner.trimmingCharacters(in: .whitespaces).isEmpty
        }
        if trimmed.hasPrefix("\\["), trimmed.hasSuffix("\\]"), trimmed.count > 4 {
            let inner = trimmed.dropFirst(2).dropLast(2)
            return !inner.contains("\\]") && !inner.trimmingCharacters(in: .whitespaces).isEmpty
        }
        return false
    }

    private static func parseMathBlock(
        lines: [String],
        startIndex: Int
    ) -> (text: String, isClosed: Bool, nextIndex: Int)? {
        let trimmed = lines[startIndex].trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("$$") {
            return parseDelimitedMathBlock(
                lines: lines,
                startIndex: startIndex,
                trimmed: trimmed,
                open: "$$",
                close: "$$"
            )
        }
        if trimmed.hasPrefix("\\[") {
            return parseDelimitedMathBlock(
                lines: lines,
                startIndex: startIndex,
                trimmed: trimmed,
                open: "\\[",
                close: "\\]"
            )
        }
        return nil
    }

    private static func parseDelimitedMathBlock(
        lines: [String],
        startIndex: Int,
        trimmed: String,
        open: String,
        close: String
    ) -> (text: String, isClosed: Bool, nextIndex: Int)? {
        let openLen = open.count
        let closeLen = close.count
        if trimmed.hasSuffix(close), trimmed.count > openLen + closeLen {
            let inner = String(trimmed.dropFirst(openLen).dropLast(closeLen))
            guard !inner.contains(close) else { return nil }
            let cleaned = inner.trimmingCharacters(in: .whitespaces)
            guard !cleaned.isEmpty else { return nil }
            return (cleaned, true, startIndex + 1)
        }

        let isBareOpener = (trimmed == open)
        let firstBody = isBareOpener ? "" : String(trimmed.dropFirst(openLen))
        if !isBareOpener, firstBody.contains(close) {
            return nil
        }

        var body: [String] = []
        if !isBareOpener {
            body.append(firstBody)
        }

        var j = startIndex + 1
        while j < lines.count {
            let raw = lines[j]
            let lt = raw.trimmingCharacters(in: .whitespaces)
            if !isBareOpener, (lt.hasPrefix("```") || lt.hasPrefix("~~~")) {
                return nil
            }
            if lt == close {
                let joined = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                return (joined, true, j + 1)
            }
            if lt.hasSuffix(close), !(close == "$$" && lt.hasSuffix("\\$$")) {
                let prefix = String(lt.dropLast(closeLen)).trimmingCharacters(in: .whitespaces)
                if !prefix.isEmpty {
                    body.append(prefix)
                }
                let joined = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                return (joined, true, j + 1)
            }
            body.append(raw)
            j += 1
        }

        guard isBareOpener else { return nil }
        let joined = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (joined, false, lines.count)
    }

    public static func parse(
        _ markdown: String,
        skipDuplicateTitle: String? = nil,
        preserveLineBreaks: Bool = false
    ) -> [MorphMarkdownBlock] {
        // Character.isNewline treats CRLF as one break, including inside tables and fenced code.
        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var result: [MorphMarkdownBlock] = []
        var i = 0
        var nextId = 0
        var listIndentStack: [Int] = []
        var previousWasBlank = false

        // GFM permits omitted outer pipes. Require a matching delimiter to distinguish a header
        // from prose containing a pipe followed by a horizontal rule.
        func tableHeader(_ line: String, at index: Int) -> [String]? {
            guard index + 1 < lines.count, line.contains("|") else { return nil }
            let delimiter = lines[index + 1].trimmingCharacters(in: .whitespaces)
            guard delimiter.contains("|"), MorphMarkdownLayout.isTableSeparatorRow(delimiter) else { return nil }
            let cells = MorphMarkdownLayout.splitTableRow(line)
            return cells.count == MorphMarkdownLayout.splitTableRow(delimiter).count ? cells : nil
        }
        func push(_ make: (Int) -> MorphMarkdownBlock) {
            result.append(make(nextId))
            nextId += 1
        }
        func pushImage(alt: String, source: String) {
            let image = MorphMarkdownInlineImage(alt: alt, source: source)
            if case .images(let id, let items)? = result.last {
                result[result.count - 1] = .images(id: id, items: items + [image])
            } else {
                push { .images(id: $0, items: [image]) }
            }
        }

        while i < lines.count {
            let rawLine = lines[i]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                previousWasBlank = true
                i += 1
                continue
            }
            let indentCols = MorphMarkdownLayout.leadingIndentColumns(rawLine)

            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                listIndentStack.removeAll()
                let isTilde = trimmed.hasPrefix("~~~")
                let fenceChar: Character = isTilde ? "~" : "`"
                let fenceByte: UInt8 = isTilde ? 0x7E : 0x60
                let fenceLen = max(3, trimmed.prefix(while: { $0 == fenceChar }).count)
                let rawLang = String(trimmed.dropFirst(fenceLen)).trimmingCharacters(in: .whitespaces)
                let language = rawLang.isEmpty ? nil : rawLang
                var code: [String] = []
                i += 1
                while i < lines.count, !hasClosingFencePrefix(lines[i], fenceByte: fenceByte, count: fenceLen) {
                    code.append(lines[i])
                    i += 1
                }
                let isClosed = i < lines.count
                i += 1
                let text = code.joined(separator: "\n")
                push { .code(id: $0, language: language, text: text, isClosed: isClosed) }
            } else if let math = parseMathBlock(lines: lines, startIndex: i) {
                listIndentStack.removeAll()
                push { .math(id: $0, text: math.text, isClosed: math.isClosed) }
                i = math.nextIndex
            } else if let img = standaloneImage(trimmed) {
                listIndentStack.removeAll()
                pushImage(alt: img.alt, source: img.source)
                i += 1
            } else if MorphMarkdownLayout.isHorizontalRule(trimmed) {
                listIndentStack.removeAll()
                push { .rule(id: $0) }
                i += 1
            } else if let heading = MorphMarkdownLayout.parseHeading(trimmed) {
                listIndentStack.removeAll()
                i += 1
                if heading.level == 1, result.isEmpty,
                   let dup = skipDuplicateTitle?.trimmingCharacters(in: .whitespaces),
                   heading.text.caseInsensitiveCompare(dup) == .orderedSame {
                    previousWasBlank = false
                    continue
                }
                push { .heading(id: $0, level: heading.level, text: heading.text) }
            } else if let headers = tableHeader(trimmed, at: i) {
                listIndentStack.removeAll()
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let row = lines[i].trimmingCharacters(in: .whitespaces)
                    guard row.hasPrefix("|") || (row.contains("|") && !startsBlock(row)) else { break }
                    rows.append(MorphMarkdownLayout.splitTableRow(row))
                    i += 1
                }
                push { .table(id: $0, headers: headers, rows: rows) }
            } else if let task = MorphMarkdownLayout.parseTaskMarker(trimmed) {
                let depth = MorphMarkdownLayout.resolveListDepth(columns: indentCols, indentStack: &listIndentStack)
                push { .task(id: $0, depth: depth, checked: task.checked, text: normalizeListItemText(task.rest)) }
                i += 1
            } else if let bulletText = MorphMarkdownLayout.parseBulletMarker(trimmed) {
                let depth = MorphMarkdownLayout.resolveListDepth(columns: indentCols, indentStack: &listIndentStack)
                push { .bullet(id: $0, depth: depth, text: normalizeListItemText(bulletText)) }
                i += 1
            } else if let numbered = MorphMarkdownLayout.parseNumberedMarker(trimmed) {
                let depth = MorphMarkdownLayout.resolveListDepth(columns: indentCols, indentStack: &listIndentStack)
                push { .numbered(id: $0, depth: depth, marker: numbered.marker, text: normalizeListItemText(numbered.rest)) }
                i += 1
            } else if trimmed.hasPrefix(">") {
                listIndentStack.removeAll()
                var quoteLines: [String] = []
                while i < lines.count {
                    let qTrimmed = lines[i].trimmingCharacters(in: .whitespaces)
                    if qTrimmed.hasPrefix(">") {
                        var inner = String(qTrimmed.dropFirst())
                        if inner.hasPrefix(" ") || inner.hasPrefix("\t") {
                            inner.removeFirst()
                        }
                        quoteLines.append(inner)
                        i += 1
                    } else {
                        break
                    }
                }
                let text = quoteLines.joined(separator: "\n")
                push { .quote(id: $0, text: text) }
            } else if !previousWasBlank, indentCols >= 2, let last = result.last, last.layoutKind.isList {
                let joiner = preserveLineBreaks ? "\n" : " "
                switch last {
                case .bullet(let id, let depth, let existing):
                    result[result.count - 1] = .bullet(id: id, depth: depth, text: existing + joiner + trimmed)
                case .task(let id, let depth, let checked, let existing):
                    result[result.count - 1] = .task(id: id, depth: depth, checked: checked, text: existing + joiner + trimmed)
                case .numbered(let id, let depth, let marker, let existing):
                    result[result.count - 1] = .numbered(id: id, depth: depth, marker: marker, text: existing + joiner + trimmed)
                default:
                    break
                }
                i += 1
            } else {
                listIndentStack.removeAll()
                var paragraph = [trimmed]
                i += 1
                while i < lines.count {
                    let next = lines[i].trimmingCharacters(in: .whitespaces)
                    if next.isEmpty || startsBlock(next) || tableHeader(next, at: i) != nil || parseMathBlock(lines: lines, startIndex: i) != nil { break }
                    paragraph.append(next)
                    i += 1
                }
                let text = paragraph.joined(separator: preserveLineBreaks ? "\n" : " ")
                for seg in splitEmbeddedImages(text) {
                    if seg.isImage {
                        pushImage(alt: seg.alt, source: seg.value)
                    } else {
                        push { .paragraph(id: $0, text: seg.value) }
                    }
                }
            }
            previousWasBlank = false
        }
        return result
    }

    /// Extracts all top-level headings from Markdown with GitHub-style slugs and block indices matching `parse(...)`.
    public static func extractHeadings(
        markdown: String,
        skipDuplicateTitle: String? = nil
    ) -> [MorphMarkdownHeading] {
        let blocks = parse(markdown, skipDuplicateTitle: skipDuplicateTitle, preserveLineBreaks: false)
        return extractHeadings(from: blocks)
    }

    /// Generates a GitHub-style slug for a Markdown heading.
    public static func headingSlug(for text: String) -> String {
        let visible = visibleInlineText(text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !visible.isEmpty else { return "" }

        var out = ""
        out.reserveCapacity(visible.count)
        var lastWasDash = true

        for ch in visible {
            if ch.isLetter || ch.isNumber {
                out.append(ch)
                lastWasDash = false
            } else if ch == "_" {
                out.append("_")
                lastWasDash = false
            } else if ch.isWhitespace || ch == "-" {
                if !lastWasDash {
                    out.append("-")
                    lastWasDash = true
                }
            }
        }
        while out.last == "-" {
            out.removeLast()
        }
        return out
    }

    /// Extracts all top-level headings from already-parsed `MorphMarkdownBlock`s without re-parsing.
    public static func extractHeadings(from blocks: [MorphMarkdownBlock]) -> [MorphMarkdownHeading] {
        var headings: [MorphMarkdownHeading] = []
        for block in blocks {
            guard case .heading(let blockId, let level, let rawText) = block else { continue }
            let plainText = visibleInlineText(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
            let slug = headingSlug(for: plainText)
            headings.append(
                MorphMarkdownHeading(
                    id: "\(blockId)-\(slug)",
                    level: level,
                    text: plainText,
                    slug: slug,
                    blockIndex: blockId
                )
            )
        }
        return headings
    }

    /// Extracts every inline image that `MorphMarkdownText` renders from `markdown`, preserving visual order
    /// across paragraphs, image rows, list items, blockquotes, and tables while ignoring code and math blocks.
    public static func renderedImages(
        in markdown: String,
        preserveLineBreaks: Bool = false
    ) -> [MorphMarkdownInlineImage] {
        guard containsImageMarker(markdown) else { return [] }
        let blocks = parse(markdown, skipDuplicateTitle: nil, preserveLineBreaks: preserveLineBreaks)
        return renderedImages(from: blocks, preserveLineBreaks: preserveLineBreaks)
    }

    /// Extracts every rendered inline image from already-parsed `MorphMarkdownBlock`s.
    public static func renderedImages(
        from blocks: [MorphMarkdownBlock],
        preserveLineBreaks: Bool = false
    ) -> [MorphMarkdownInlineImage] {
        var out: [MorphMarkdownInlineImage] = []
        func appendEmbedded(from text: String) {
            guard cellHasImage(text) else { return }
            for segment in splitEmbeddedImages(text) where segment.isImage {
                out.append(MorphMarkdownInlineImage(alt: segment.alt, source: segment.value))
            }
        }
        for block in blocks {
            switch block {
            case .images(_, let items):
                out.append(contentsOf: items)
            case .bullet(_, _, let text), .task(_, _, _, let text), .numbered(_, _, _, let text):
                appendEmbedded(from: text)
            case .quote(_, let text):
                out.append(contentsOf: renderedImages(in: text, preserveLineBreaks: preserveLineBreaks))
            case .table(_, let headers, let rows):
                for cell in headers {
                    appendEmbedded(from: cell)
                }
                for row in rows {
                    for cell in row {
                        appendEmbedded(from: cell)
                    }
                }
            case .heading, .code, .rule, .math, .paragraph:
                break
            }
        }
        return out
    }

    /// Zero-allocation UTF-8 leading-whitespace check for closing code fences inside fenced code blocks.
    private static func hasClosingFencePrefix(_ line: String, fenceByte: UInt8, count: Int) -> Bool {
        let utf8 = line.utf8
        var idx = utf8.startIndex
        let end = utf8.endIndex
        while idx < end {
            let b = utf8[idx]
            if b == 0x20 || b == 0x09 {
                idx = utf8.index(after: idx)
            } else if b >= 0x80 {
                // Rare non-ASCII leading whitespace (e.g. NBSP): fall back to Foundation trimming.
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                var matched = 0
                for tb in trimmed.utf8 {
                    if tb == fenceByte {
                        matched += 1
                        if matched == count { return true }
                    } else {
                        return false
                    }
                }
                return matched >= count
            } else {
                break
            }
        }
        var matched = 0
        while idx < end, matched < count, utf8[idx] == fenceByte {
            matched += 1
            idx = utf8.index(after: idx)
        }
        return matched == count
    }

    /// Fast scan ruling out non-prose constructs (code fences, tables, images) inside a blockquote
    /// so ordinary callout quotes never incur a redundant nested `parse(...)` pass in `selectableSegments`.
    private static func quoteMayContainNonProse(_ text: String) -> Bool {
        containsImageMarker(text)
            || text.contains("```")
            || text.contains("~~~")
            || text.contains("|")
            || text.contains("$$")
            || text.contains("\\[")
    }

    /// Chunk ceilings for contiguous prose segments so multi-hundred-paragraph docs and huge replies never
    /// produce a single giant non-scrolling `UITextView` backing layer on iOS while normal replies stay one segment.
    public static let maxBlocksPerProseSegment = 48
    public static let maxUTF8BytesPerProseSegment = 10_000

    private static func approxProseUTF8Bytes(_ block: MorphMarkdownBlock) -> Int {
        switch block {
        case .heading(_, _, let text), .paragraph(_, let text), .quote(_, let text),
             .bullet(_, _, let text), .task(_, _, _, let text), .numbered(_, _, _, let text):
            return text.utf8.count
        case .rule:
            return 16
        case .code, .images, .table, .math:
            return 0
        }
    }

    public static func selectableSegments(
        _ blocks: [MorphMarkdownBlock],
        preserveLineBreaks: Bool
    ) -> [MorphMarkdownSelectableSegment] {
        var segments: [MorphMarkdownSelectableSegment] = []
        var run: [MorphMarkdownBlock] = []
        var runGap: Double = 0
        var runBytes = 0

        func flush() {
            guard let first = run.first else { return }
            segments.append(MorphMarkdownSelectableSegment(id: first.id, topGap: runGap, content: .text(run)))
            run = []
            runBytes = 0
        }

        for (index, block) in blocks.enumerated() {
            let previous = index > 0 ? blocks[index - 1].layoutKind : nil
            let gap = MorphMarkdownLayout.topSpacing(previous: previous, current: block.layoutKind)
            if isProse(block, preserveLineBreaks: preserveLineBreaks) {
                let blockBytes = approxProseUTF8Bytes(block)
                if !run.isEmpty,
                   (run.count >= maxBlocksPerProseSegment || runBytes + blockBytes > maxUTF8BytesPerProseSegment) {
                    flush()
                }
                if run.isEmpty { runGap = gap }
                run.append(block)
                runBytes += blockBytes
            } else {
                flush()
                segments.append(MorphMarkdownSelectableSegment(id: block.id, topGap: gap, content: .block(block)))
            }
        }
        flush()
        return segments
    }

    /// Whether a block can live inside the macOS prose text view. A quote can when everything in it can.
    public static func isProse(_ block: MorphMarkdownBlock, preserveLineBreaks: Bool) -> Bool {
        switch block {
        case .heading, .paragraph, .rule:
            return true
        case .bullet(_, _, let text), .task(_, _, _, let text), .numbered(_, _, _, let text):
            return !cellHasImage(text)
        case .quote(_, let text):
            guard quoteMayContainNonProse(text) else { return true }
            return parse(text, skipDuplicateTitle: nil, preserveLineBreaks: preserveLineBreaks)
                .allSatisfy { isProse($0, preserveLineBreaks: preserveLineBreaks) }
        case .code, .images, .table, .math:
            return false
        }
    }

    private static func normalizeListItemText(_ text: String) -> String {
        if let heading = MorphMarkdownLayout.parseHeading(text) {
            return "**\(heading.text)**"
        }
        return text
    }

    private static func parseHTMLImageTag(_ tag: String) -> (alt: String, source: String)? {
        let ns = tag as NSString
        guard let regex = imgSrcRegex,
              let match = regex.firstMatch(in: tag, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        var src = ""
        for idx in 1..<match.numberOfRanges {
            let r = match.range(at: idx)
            if r.location != NSNotFound {
                src = ns.substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        guard !src.isEmpty else { return nil }
        var alt = ""
        if let altRegex = imgAltRegex,
           let altMatch = altRegex.firstMatch(in: tag, range: NSRange(location: 0, length: ns.length)) {
            for idx in 1..<altMatch.numberOfRanges {
                let r = altMatch.range(at: idx)
                if r.location != NSNotFound {
                    alt = ns.substring(with: r)
                    break
                }
            }
        }
        return (alt, src)
    }

    private static func stripImageTitle(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("<"), s.hasSuffix(">"), s.count >= 2 {
            s = String(s.dropFirst().dropLast())
        }
        if let space = s.firstIndex(of: " "),
           (s[space...].contains("\"") || s[space...].contains("'")) {
            s = String(s[..<space])
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
