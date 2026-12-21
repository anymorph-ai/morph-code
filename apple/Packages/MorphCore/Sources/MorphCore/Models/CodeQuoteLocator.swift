import Foundation

/// Exact location of a quoted passage inside a rendered message so clicking a quote card can scroll to
/// and select the passage rather than jumping to the top of the message.
public struct CodeQuoteLocation: Equatable, Hashable, Sendable {
    public enum Container: Equatable, Hashable, Sendable {
        case answer
        case note(blockId: String)
    }

    public let messageId: String
    public let container: Container
    public let quoteScope: [Int]
    public let segmentId: Int
    public let utf16Range: Range<Int>

    public init(
        messageId: String,
        container: Container,
        quoteScope: [Int] = [],
        segmentId: Int,
        utf16Range: Range<Int>
    ) {
        self.messageId = messageId
        self.container = container
        self.quoteScope = quoteScope
        self.segmentId = segmentId
        self.utf16Range = utf16Range
    }

    /// Segment anchor ID matching `MorphMarkdownText` / `CodeThreadFindAnchor` for SwiftUI scroll fallback.
    public var proseSegmentAnchorId: String {
        switch container {
        case .answer:
            return CodeThreadFindAnchor.proseSegment(messageId: messageId, quoteScope: quoteScope, segmentId: segmentId)
        case .note(let blockId):
            return CodeThreadFindAnchor.proseSegment(messageId: "\(messageId):note:\(blockId)", quoteScope: quoteScope, segmentId: segmentId)
        }
    }
}

/// Per-message quote jump instruction passed down only to the targeted message row so untouched rows keep
/// full `Equatable` stability.
public struct CodeMessageQuoteJumpTarget: Equatable, Sendable {
    public let location: CodeQuoteLocation
    public let seq: Int

    public init(location: CodeQuoteLocation, seq: Int) {
        self.location = location
        self.seq = seq
    }

    public func proseRange(
        for container: CodeQuoteLocation.Container,
        quoteScope: [Int] = [],
        segmentId: Int
    ) -> Range<Int>? {
        guard location.container == container,
              location.quoteScope == quoteScope,
              location.segmentId == segmentId else {
            return nil
        }
        return location.utf16Range
    }
}

/// Resolves a `CodeQuote` back to the exact prose segment and UTF-16 range inside its source `CodeMessage`.
///
/// Honors stored selection coordinates (`sourceBlockId`, `sourceSegmentId`, `sourceUtf16Start`, `sourceUtf16Length`)
/// when validated against the rendered text so duplicate phrases jump to the exact occurrence quoted, and falls back
/// to normalized Markdown-to-storage text matching for legacy quotes or quotes from older daemons.
public enum CodeQuoteLocator {
    private struct ProseCandidate {
        let container: CodeQuoteLocation.Container
        let quoteScope: [Int]
        let segmentId: Int
        let storageString: String
    }

    private struct NormalizedStream {
        let text: String
        let utf16Starts: [Int]
        let utf16Ends: [Int]
    }

    public static func locate(quote: CodeQuote, in message: CodeMessage) -> CodeQuoteLocation? {
        let normalizedQuote = normalizeQuoteForMatching(quote.text)
        guard !normalizedQuote.isEmpty else { return nil }

        let truncatedPrefix: String? = {
            guard normalizedQuote.hasSuffix("…"), normalizedQuote.count >= 16 else { return nil }
            let trimmed = String(normalizedQuote.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }()

        let candidates = proseCandidates(for: message, quote: quote)
        guard !candidates.isEmpty else { return nil }

        // Pass 1: honor explicit selection range hint when present and text-compatible.
        if let hintRange = quote.sourceUTF16Range {
            let hintSegmentId = quote.sourceSegmentId ?? 0
            for candidate in candidates where candidate.segmentId == hintSegmentId {
                if let expectedBlockId = quote.sourceBlockId, !expectedBlockId.isEmpty {
                    guard case .note(let bid) = candidate.container, bid == expectedBlockId else { continue }
                } else if quote.sourceKind == CodeQuote.SourceKind.answer {
                    guard candidate.container == .answer else { continue }
                } else if quote.sourceKind == CodeQuote.SourceKind.note {
                    guard case .note = candidate.container else { continue }
                }

                guard let slice = utf16Substring(of: candidate.storageString, range: hintRange) else {
                    continue
                }
                let normalizedSlice = buildNormalizedStream(slice).text
                if matchesNormalized(slice: normalizedSlice, quote: normalizedQuote, truncatedPrefix: truncatedPrefix) {
                    return CodeQuoteLocation(
                        messageId: message.id,
                        container: candidate.container,
                        quoteScope: candidate.quoteScope,
                        segmentId: candidate.segmentId,
                        utf16Range: hintRange
                    )
                }
            }
        }

        // Pass 2: normalized text matching across prose segments (exact first, then case-insensitive, then ellipsis prefix).
        // Build normalized streams once per candidate instead of up to 3× across the fallback passes.
        let streams = candidates.map { (candidate: $0, stream: buildNormalizedStream($0.storageString)) }
        for entry in streams {
            if let range = matchRange(of: normalizedQuote, in: entry.stream, caseInsensitive: false) {
                return CodeQuoteLocation(
                    messageId: message.id,
                    container: entry.candidate.container,
                    quoteScope: entry.candidate.quoteScope,
                    segmentId: entry.candidate.segmentId,
                    utf16Range: range
                )
            }
        }
        for entry in streams {
            if let range = matchRange(of: normalizedQuote, in: entry.stream, caseInsensitive: true) {
                return CodeQuoteLocation(
                    messageId: message.id,
                    container: entry.candidate.container,
                    quoteScope: entry.candidate.quoteScope,
                    segmentId: entry.candidate.segmentId,
                    utf16Range: range
                )
            }
        }
        if let prefix = truncatedPrefix {
            for entry in streams {
                if let range = matchRange(of: prefix, in: entry.stream, caseInsensitive: true) {
                    return CodeQuoteLocation(
                        messageId: message.id,
                        container: entry.candidate.container,
                        quoteScope: entry.candidate.quoteScope,
                        segmentId: entry.candidate.segmentId,
                        utf16Range: range
                    )
                }
            }
        }
        return nil
    }

    // MARK: - Candidate Collection

    private static func proseCandidates(for message: CodeMessage, quote: CodeQuote) -> [ProseCandidate] {
        let noteBlocks = visibleNoteBlocks(in: message)
        var orderedNotes: [CodeTurnBlock] = noteBlocks
        if let blockId = quote.sourceBlockId, !blockId.isEmpty,
           let preferredIndex = orderedNotes.firstIndex(where: { $0.id == blockId }) {
            let preferred = orderedNotes.remove(at: preferredIndex)
            orderedNotes.insert(preferred, at: 0)
        }

        var result: [ProseCandidate] = []
        let appendAnswer: () -> Void = {
            guard !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            collectProseSegments(
                markdown: message.content,
                container: .answer,
                quoteScope: [],
                into: &result
            )
        }
        let appendNotes: () -> Void = {
            for note in orderedNotes {
                let trimmed = (note.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                collectProseSegments(
                    markdown: trimmed,
                    container: .note(blockId: note.id),
                    quoteScope: [],
                    into: &result
                )
            }
        }

        if quote.sourceKind == CodeQuote.SourceKind.note {
            appendNotes()
            appendAnswer()
        } else {
            appendAnswer()
            appendNotes()
        }
        return result
    }

    private static func visibleNoteBlocks(in message: CodeMessage) -> [CodeTurnBlock] {
        let blocks = message.blocks ?? []
        guard !blocks.isEmpty else { return [] }
        let firstWorkIndex = blocks.firstIndex(where: {
            $0.isStep || ($0.kind == "text" && !($0.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        })
        let workLogBlocks = blocks.enumerated().compactMap { index, block -> CodeTurnBlock? in
            if block.kind == "user_input" { return nil }
            if block.kind == "model_switch" {
                guard let firstWorkIndex, index > firstWorkIndex else { return nil }
            }
            return block
        }
        let items = CodeTurnSummary.workItems(workLogBlocks, answer: message.content)
        return items.compactMap { item -> CodeTurnBlock? in
            if case .note(let block) = item { return block }
            return nil
        }
    }

    private static func collectProseSegments(
        markdown: String,
        container: CodeQuoteLocation.Container,
        quoteScope: [Int],
        into out: inout [ProseCandidate]
    ) {
        let blocks = MorphMarkdownDocument.parse(markdown, skipDuplicateTitle: nil, preserveLineBreaks: false)
        let segments = MorphMarkdownDocument.selectableSegments(blocks, preserveLineBreaks: false)
        for segment in segments {
            switch segment.content {
            case .text(let proseBlocks):
                let mirror = CodeThreadFind.buildProseStorageMirror(blocks: proseBlocks, preserveLineBreaks: false)
                if !mirror.storageString.isEmpty {
                    out.append(ProseCandidate(
                        container: container,
                        quoteScope: quoteScope,
                        segmentId: segment.id,
                        storageString: mirror.storageString
                    ))
                }
            case .block(let block):
                if case .quote(let blockId, let text) = block {
                    collectProseSegments(
                        markdown: text,
                        container: container,
                        quoteScope: quoteScope + [blockId],
                        into: &out
                    )
                }
            }
        }
    }

    // MARK: - Normalization & Matching

    /// Converts quoted Markdown text (as reconstructed by `MorphSelectableTextExtraction.markdownText`) into
    /// whitespace-collapsed visible plain text compatible with `buildNormalizedStream`.
    public static func normalizeQuoteForMatching(_ raw: String) -> String {
        let unified = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var pieces: [String] = []
        for rawLine in unified.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = Substring(rawLine).drop(while: { $0 == " " || $0 == "\t" })
            // Strip leading blockquote marks (`> `).
            while line.hasPrefix(">") {
                line = line.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
            }
            // Strip horizontal rule lines (`---`, `***`, `___`).
            if isHorizontalRuleLine(line) {
                continue
            }
            // Strip heading marks (`# ` through `###### `).
            if line.hasPrefix("#") {
                let marks = line.prefix(while: { $0 == "#" })
                let rest = line.dropFirst(marks.count)
                if marks.count <= 6, rest.isEmpty || rest.hasPrefix(" ") {
                    line = rest.drop(while: { $0 == " " || $0 == "\t" })
                }
            }
            // Strip task / bullet / ordered list markers.
            line = stripListMarker(from: line)
            let visible = MorphMarkdownDocument.visibleInlineText(String(line))
            let collapsed = collapseWhitespace(visible)
            if !collapsed.isEmpty {
                pieces.append(collapsed)
            }
        }
        return pieces.joined(separator: " ")
    }

    private static func isHorizontalRuleLine(_ line: Substring) -> Bool {
        let trimmed = line.filter { $0 != " " && $0 != "\t" }
        guard trimmed.count >= 3, let first = trimmed.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return trimmed.allSatisfy { $0 == first }
    }

    private static func stripListMarker(from line: Substring) -> Substring {
        // Task list: `- [x] `, `- [X] `, `- [ ] ` (also `*` or `+`)
        if let first = line.first, first == "-" || first == "*" || first == "+" {
            let afterBullet = line.dropFirst()
            if afterBullet.hasPrefix(" [ ] ") || afterBullet.hasPrefix(" [x] ") || afterBullet.hasPrefix(" [X] ") {
                return afterBullet.dropFirst(5).drop(while: { $0 == " " || $0 == "\t" })
            }
            if afterBullet.hasPrefix(" ") || afterBullet.hasPrefix("\t") {
                return afterBullet.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
            }
        }
        // Ordered list: `1. ` or `1) `
        let digits = line.prefix(while: { $0.isASCII && $0.isNumber })
        if !digits.isEmpty {
            let afterDigits = line.dropFirst(digits.count)
            if let punct = afterDigits.first, punct == "." || punct == ")" {
                let afterPunct = afterDigits.dropFirst()
                if afterPunct.hasPrefix(" ") || afterPunct.hasPrefix("\t") {
                    return afterPunct.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
                }
            }
        }
        return line
    }

    private static func collapseWhitespace(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var pendingSpace = false
        for scalar in text.unicodeScalars {
            if scalar == "\u{200B}" || scalar == "\u{FFFC}" { continue }
            if isNormalizableSpace(scalar) {
                if !out.isEmpty {
                    pendingSpace = true
                }
                continue
            }
            if pendingSpace {
                out.append(" ")
                pendingSpace = false
            }
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    private static func isNormalizableSpace(_ scalar: UnicodeScalar) -> Bool {
        scalar == " "
            || scalar == "\t"
            || scalar == "\n"
            || scalar == "\r"
            || scalar == "\u{00A0}"
            || scalar == "\u{2028}"
            || scalar == "\u{2029}"
    }

    /// Normalizes a TextKit storage string (stripping drawn list markers and collapsing whitespace) while recording
    /// exact UTF-16 start/end offsets in the original storage string for every emitted character.
    private static func buildNormalizedStream(_ storage: String) -> NormalizedStream {
        var chars: [Character] = []
        var starts: [Int] = []
        var ends: [Int] = []
        chars.reserveCapacity(storage.count)
        starts.reserveCapacity(storage.count)
        ends.reserveCapacity(storage.count)

        var idx = storage.startIndex
        var utf16Pos = 0
        var atLineStart = true
        var pendingSpace = false

        while idx < storage.endIndex {
            if atLineStart {
                if let skipped = skipDrawnListMarker(in: storage, from: idx) {
                    utf16Pos += skipped.utf16Count
                    idx = skipped.nextIndex
                    atLineStart = false
                    continue
                }
            }

            let ch = storage[idx]
            let chUTF16 = ch.utf16.count
            let nextIdx = storage.index(after: idx)

            if ch == "\n" {
                atLineStart = true
                if !chars.isEmpty {
                    pendingSpace = true
                }
                utf16Pos += chUTF16
                idx = nextIdx
                continue
            }

            atLineStart = false

            if ch == "\u{200B}" || ch == "\u{FFFC}" {
                utf16Pos += chUTF16
                idx = nextIdx
                continue
            }

            if ch.unicodeScalars.allSatisfy(isNormalizableSpace) {
                if !chars.isEmpty {
                    pendingSpace = true
                }
                utf16Pos += chUTF16
                idx = nextIdx
                continue
            }

            if pendingSpace {
                chars.append(" ")
                starts.append(utf16Pos)
                ends.append(utf16Pos)
                pendingSpace = false
            }

            chars.append(ch)
            starts.append(utf16Pos)
            ends.append(utf16Pos + chUTF16)

            utf16Pos += chUTF16
            idx = nextIdx
        }

        return NormalizedStream(
            text: String(chars),
            utf16Starts: starts,
            utf16Ends: ends
        )
    }

    /// Skips drawn list prefixes emitted by `CodeThreadFind.buildProseStorageMirror` / `MorphSelectableMarkdownBuilder`:
    /// `•\t`, `◦\t`, `–\t`, `\u{FFFC}\t`, or `<digits>.\t` / `<digits>)\t`.
    private static func skipDrawnListMarker(
        in storage: String,
        from start: String.Index
    ) -> (nextIndex: String.Index, utf16Count: Int)? {
        guard start < storage.endIndex else { return nil }
        let first = storage[start]
        if first == "•" || first == "◦" || first == "–" || first == "\u{FFFC}" {
            let afterFirst = storage.index(after: start)
            if afterFirst < storage.endIndex, storage[afterFirst] == "\t" {
                let next = storage.index(after: afterFirst)
                return (next, first.utf16.count + 1)
            }
            return nil
        }
        // Ordered list marker: digits + `.` or `)` + `\t`
        var cur = start
        var count = 0
        var hasDigits = false
        while cur < storage.endIndex, let scalar = storage[cur].unicodeScalars.first,
              storage[cur].unicodeScalars.count == 1,
              scalar >= "0" && scalar <= "9" {
            hasDigits = true
            count += 1
            cur = storage.index(after: cur)
        }
        guard hasDigits, cur < storage.endIndex else { return nil }
        let punct = storage[cur]
        guard punct == "." || punct == ")" else { return nil }
        let afterPunct = storage.index(after: cur)
        guard afterPunct < storage.endIndex, storage[afterPunct] == "\t" else { return nil }
        let next = storage.index(after: afterPunct)
        return (next, count + 2)
    }

    private static func matchRange(
        of needle: String,
        in stream: NormalizedStream,
        caseInsensitive: Bool
    ) -> Range<Int>? {
        guard !needle.isEmpty, !stream.text.isEmpty, stream.text.count == stream.utf16Starts.count else {
            return nil
        }
        let options: String.CompareOptions = caseInsensitive ? [.caseInsensitive] : []
        guard let found = stream.text.range(of: needle, options: options, locale: .current) else {
            return nil
        }
        let startOffset = stream.text.distance(from: stream.text.startIndex, to: found.lowerBound)
        let endOffset = stream.text.distance(from: stream.text.startIndex, to: found.upperBound)
        guard startOffset >= 0, endOffset > startOffset, endOffset <= stream.utf16Starts.count else {
            return nil
        }
        let utf16Start = stream.utf16Starts[startOffset]
        let utf16End = stream.utf16Ends[endOffset - 1]
        guard utf16Start < utf16End else { return nil }
        return utf16Start..<utf16End
    }

    private static func matchesNormalized(
        slice: String,
        quote: String,
        truncatedPrefix: String?
    ) -> Bool {
        if slice.isEmpty { return false }
        if slice == quote || slice.compare(quote, options: [.caseInsensitive], locale: .current) == .orderedSame {
            return true
        }
        if let prefix = truncatedPrefix,
           slice.range(of: prefix, options: [.caseInsensitive, .anchored], locale: .current) != nil {
            return true
        }
        return false
    }

    private static func utf16Substring(of string: String, range: Range<Int>) -> String? {
        let utf16 = string.utf16
        guard range.lowerBound >= 0, range.upperBound <= utf16.count, range.lowerBound < range.upperBound else {
            return nil
        }
        let lower = utf16.index(utf16.startIndex, offsetBy: range.lowerBound)
        let upper = utf16.index(utf16.startIndex, offsetBy: range.upperBound)
        return String(utf16[lower..<upper])
    }
}
