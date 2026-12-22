import Foundation

/// Keeps Markdown that is still streaming from flashing its raw syntax.
///
/// The text arrives a few characters at a time, so its last line is often cut in the middle of a span: `**bold`,
/// `` `code ``, `[link](ur`, a table header whose separator row has not come yet, or a bare `#` or `-`. Rendered
/// as is, those show their markers until the closing characters land. `stabilize` rewrites only that last line so it
/// renders the way it will once it is complete. Fenced code is left to the renderer, which already draws an open fence.
public enum MorphStreamingMarkdown {
    /// Incremental split output returned by `advanceStableSplit(in:fromUTF8Offset:)`.
    public struct StableSplitResult: Equatable, Sendable {
        /// Newly completed top-level Markdown blocks since `fromUTF8Offset` (empty if no new blank-line boundary).
        public let newlyCommitted: String
        /// Active trailing Markdown from `nextUTF8Offset` to the end of `text`.
        public let liveTail: String
        /// UTF-8 byte offset where `liveTail` begins; pass as `fromUTF8Offset` on the next streaming tick.
        public let nextUTF8Offset: Int

        public init(newlyCommitted: String, liveTail: String, nextUTF8Offset: Int) {
            self.newlyCommitted = newlyCommitted
            self.liveTail = liveTail
            self.nextUTF8Offset = nextUTF8Offset
        }
    }

    /// Splits streaming Markdown into a completed top-level block prefix (`stable`) that will not change as more
    /// characters stream in, and an active trailing section (`liveTail`). Splitting at the last blank-line boundary
    /// outside fenced code blocks lets the UI render completed paragraphs/code blocks from `RenderCache` while
    /// re-parsing only the active tail paragraph per tick.
    public static func splitStablePrefix(_ text: String) -> (stable: String, liveTail: String) {
        let split = advanceStableSplit(in: text, fromUTF8Offset: 0)
        return (split.newlyCommitted, split.liveTail)
    }

    /// Advances the stable/live split incrementally from `fromUTF8Offset` in O(tail) time instead of rescanning from
    /// byte 0 on every streaming token.
    ///
    /// Pass `0` on the first tick, then pass the previous result's `nextUTF8Offset` on subsequent ticks as `text`
    /// grows. Whenever `newlyCommitted` is non-empty, append it to the committed block list and render only `liveTail`.
    public static func advanceStableSplit(in text: String, fromUTF8Offset offset: Int) -> StableSplitResult {
        let utf8 = text.utf8
        let totalBytes = utf8.count
        guard totalBytes > 0 else {
            return StableSplitResult(newlyCommitted: "", liveTail: "", nextUTF8Offset: 0)
        }
        let clampedOffset = max(0, min(offset, totalBytes))
        guard clampedOffset < totalBytes else {
            return StableSplitResult(newlyCommitted: "", liveTail: "", nextUTF8Offset: totalBytes)
        }

        let scanStart = utf8.index(utf8.startIndex, offsetBy: clampedOffset)
        let endIdx = utf8.endIndex

        var openFenceByte: UInt8 = 0
        var openFenceLen = 0
        var openMathClose: UInt8 = 0 // 0 = none, 1 = "$$", 2 = "\\]"

        var lastNonBlankEnd: String.Index? = nil
        var pendingCommittedEnd: String.Index? = nil
        var sawBlankSinceLastNonBlank = false

        var bestCommittedEnd: String.Index? = nil
        var bestTailStart: String.Index? = nil

        var lineStart = scanStart
        var idx = scanStart

        while true {
            let atEnd = (idx == endIdx)
            if atEnd || utf8[idx] == 0x0A {
                // Trim ASCII spaces, tabs, and '\r' directly in UTF-8.
                var tStart = lineStart
                while tStart < idx {
                    let b = utf8[tStart]
                    if b == 0x20 || b == 0x09 || b == 0x0D {
                        tStart = utf8.index(after: tStart)
                    } else {
                        break
                    }
                }
                var tEnd = idx
                while tEnd > tStart {
                    let prev = utf8.index(before: tEnd)
                    let b = utf8[prev]
                    if b == 0x20 || b == 0x09 || b == 0x0D {
                        tEnd = prev
                    } else {
                        break
                    }
                }
                let isBlank = (tStart == tEnd)

                if openFenceByte != 0 {
                    var run = 0
                    var c = tStart
                    while c < tEnd && utf8[c] == openFenceByte {
                        run += 1
                        c = utf8.index(after: c)
                    }
                    if run >= openFenceLen && c == tEnd {
                        openFenceByte = 0
                        openFenceLen = 0
                    }
                    if !isBlank {
                        lastNonBlankEnd = idx
                    }
                } else if openMathClose != 0 {
                    if openMathClose == 1 {
                        if utf8MatchesClosingDoubleDollar(utf8, start: tStart, end: tEnd) {
                            openMathClose = 0
                        }
                    } else {
                        if utf8EndsWith(utf8, start: tStart, end: tEnd, b0: 0x5C, b1: 0x5D) { // "\]"
                            openMathClose = 0
                        }
                    }
                    if !isBlank {
                        lastNonBlankEnd = idx
                    }
                } else if isBlank {
                    if let prevEnd = lastNonBlankEnd, !sawBlankSinceLastNonBlank {
                        pendingCommittedEnd = prevEnd
                        sawBlankSinceLastNonBlank = true
                    }
                } else {
                    if sawBlankSinceLastNonBlank, let committed = pendingCommittedEnd {
                        bestCommittedEnd = committed
                        bestTailStart = lineStart
                        sawBlankSinceLastNonBlank = false
                    }
                    lastNonBlankEnd = idx

                    let firstByte = utf8[tStart]
                    if firstByte == 0x60 || firstByte == 0x7E { // '`' or '~'
                        var run = 0
                        var c = tStart
                        while c < tEnd && utf8[c] == firstByte {
                            run += 1
                            c = utf8.index(after: c)
                        }
                        if run >= 3 {
                            openFenceByte = firstByte
                            openFenceLen = run
                        }
                    } else if firstByte == 0x24 { // '$'
                        if let next = utf8Next(utf8, after: tStart, limit: tEnd), utf8[next] == 0x24 {
                            let afterOpen = utf8.index(after: next)
                            if afterOpen == tEnd {
                                openMathClose = 1
                            } else if utf8[afterOpen] == 0x5C && !utf8ContainsPair(utf8, start: afterOpen, end: tEnd, b0: 0x24, b1: 0x24) {
                                openMathClose = 1
                            }
                        }
                    } else if firstByte == 0x5C { // '\'
                        if let next = utf8Next(utf8, after: tStart, limit: tEnd), utf8[next] == 0x5B { // '['
                            let afterOpen = utf8.index(after: next)
                            if afterOpen == tEnd || !utf8ContainsPair(utf8, start: afterOpen, end: tEnd, b0: 0x5C, b1: 0x5D) {
                                openMathClose = 2
                            }
                        }
                    }
                }

                if atEnd { break }
                idx = utf8.index(after: idx)
                lineStart = idx
            } else {
                idx = utf8.index(after: idx)
            }
        }

        guard let committedEnd = bestCommittedEnd, let tailStart = bestTailStart else {
            let tail = clampedOffset == 0 ? text : String(decoding: utf8[scanStart..<endIdx], as: UTF8.self)
            return StableSplitResult(newlyCommitted: "", liveTail: tail, nextUTF8Offset: clampedOffset)
        }

        let newlyCommitted = String(decoding: utf8[scanStart..<committedEnd], as: UTF8.self)
        let liveTail = String(decoding: utf8[tailStart..<endIdx], as: UTF8.self)
        let nextOffset = utf8.distance(from: utf8.startIndex, to: tailStart)
        return StableSplitResult(
            newlyCommitted: newlyCommitted,
            liveTail: liveTail,
            nextUTF8Offset: nextOffset
        )
    }

    public static func stabilize(_ text: String) -> String {
        let utf8 = text.utf8
        guard !utf8.isEmpty else { return text }

        let endIdx = utf8.endIndex
        var fenceLines = 0
        var openMathClose: UInt8 = 0 // 0 = none, 1 = "$$", 2 = "\\]"

        var prevLineStart: String.Index? = nil
        var prevLineEnd: String.Index? = nil
        var lastLineStart = utf8.startIndex

        var lineStart = utf8.startIndex
        var idx = utf8.startIndex

        while true {
            let atEnd = (idx == endIdx)
            if atEnd || utf8[idx] == 0x0A {
                let (tStart, tEnd) = utf8TrimSpaces(text, from: lineStart, to: idx)
                if utf8StartsWithTripleBacktick(utf8, start: tStart, end: tEnd) {
                    fenceLines += 1
                }
                if !atEnd {
                    // Track open math blocks across all lines before the last line.
                    if openMathClose == 1 {
                        if utf8MatchesClosingDoubleDollar(utf8, start: tStart, end: tEnd) {
                            openMathClose = 0
                        }
                    } else if openMathClose == 2 {
                        if utf8EndsWith(utf8, start: tStart, end: tEnd, b0: 0x5C, b1: 0x5D) {
                            openMathClose = 0
                        }
                    } else if utf8EqualsPair(utf8, start: tStart, end: tEnd, b0: 0x24, b1: 0x24) {
                        openMathClose = 1
                    } else if utf8EqualsPair(utf8, start: tStart, end: tEnd, b0: 0x5C, b1: 0x5B) {
                        openMathClose = 2
                    }
                    prevLineStart = lineStart
                    prevLineEnd = idx
                    idx = utf8.index(after: idx)
                    lineStart = idx
                    lastLineStart = idx
                } else {
                    break
                }
            } else {
                idx = utf8.index(after: idx)
            }
        }

        if fenceLines % 2 == 1 || openMathClose != 0 {
            return text
        }

        let lastSlice = text[lastLineStart..<endIdx]
        let (lastTrimStart, lastTrimEnd) = utf8TrimSpaces(text, from: lastLineStart, to: endIdx)
        let lastTrimmedEmpty = (lastTrimStart == lastTrimEnd)
        let lastStartsWithPipe = !lastTrimmedEmpty && utf8[lastTrimStart] == 0x7C
        let prevStartsWithPipe: Bool
        if let pStart = prevLineStart, let pEnd = prevLineEnd {
            let (ptStart, ptEnd) = utf8TrimSpaces(text, from: pStart, to: pEnd)
            prevStartsWithPipe = ptStart < ptEnd && utf8[ptStart] == 0x7C
        } else {
            prevStartsWithPipe = false
        }

        let holdsLine: Bool
        if lastStartsWithPipe {
            holdsLine = !prevStartsWithPipe
        } else {
            holdsLine = isMarkerOnlyUTF8(utf8, start: lastTrimStart, end: lastTrimEnd)
        }

        let isUnclosedMathLine: Bool
        if holdsLine || lastTrimmedEmpty {
            isUnclosedMathLine = false
        } else {
            isUnclosedMathLine = utf8StartsWithPair(utf8, start: lastTrimStart, end: lastTrimEnd, b0: 0x24, b1: 0x24)
                || utf8StartsWithPair(utf8, start: lastTrimStart, end: lastTrimEnd, b0: 0x5C, b1: 0x5B)
        }

        let rewritten: String
        let unchangedLast: Bool
        if holdsLine {
            rewritten = ""
            unchangedLast = false
        } else if isUnclosedMathLine {
            rewritten = String(lastSlice)
            unchangedLast = true
        } else {
            let lastString = String(lastSlice)
            let closed = closeInline(lastString)
            rewritten = closed
            unchangedLast = closed.isByteEqual(to: lastString)
        }

        if !hasNonSpaceContent(rewritten) {
            guard let pEnd = prevLineEnd else { return "" }
            return trimTrailingWhitespace(String(text[utf8.startIndex..<pEnd]))
        }
        if unchangedLast {
            return text
        }
        if lastLineStart == utf8.startIndex {
            return rewritten
        }
        var out = String()
        out.reserveCapacity(utf8.distance(from: utf8.startIndex, to: lastLineStart) + rewritten.utf8.count)
        out.append(contentsOf: text[utf8.startIndex..<lastLineStart])
        out.append(rewritten)
        return out
    }

    @inline(__always)
    private static func utf8Next(_ utf8: String.UTF8View, after idx: String.Index, limit: String.Index) -> String.Index? {
        let next = utf8.index(after: idx)
        return next < limit ? next : nil
    }

    /// Trims leading and trailing spaces/tabs (plus rare non-ASCII Unicode spaces such as NBSP).
    private static func utf8TrimSpaces(
        _ text: String,
        from start: String.Index,
        to end: String.Index
    ) -> (String.Index, String.Index) {
        let utf8 = text.utf8
        let scalars = text.unicodeScalars
        var s = start
        while s < end {
            let b = utf8[s]
            if b == 0x20 || b == 0x09 {
                s = utf8.index(after: s)
            } else if b >= 0x80 {
                guard let scalarIdx = s.samePosition(in: scalars) else { break }
                if CharacterSet.whitespaces.contains(scalars[scalarIdx]) {
                    s = scalars.index(after: scalarIdx)
                } else {
                    break
                }
            } else {
                break
            }
        }
        var e = end
        while e > s {
            let prev = utf8.index(before: e)
            let b = utf8[prev]
            if b == 0x20 || b == 0x09 {
                e = prev
            } else if b >= 0x80 {
                guard let scalarEnd = e.samePosition(in: scalars) else { break }
                let prevScalar = scalars.index(before: scalarEnd)
                if CharacterSet.whitespaces.contains(scalars[prevScalar]) {
                    e = prevScalar
                } else {
                    break
                }
            } else {
                break
            }
        }
        return (s, e)
    }

    private static func utf8StartsWithTripleBacktick(
        _ utf8: String.UTF8View,
        start: String.Index,
        end: String.Index
    ) -> Bool {
        var idx = start
        var count = 0
        while idx < end && count < 3 && utf8[idx] == 0x60 {
            count += 1
            idx = utf8.index(after: idx)
        }
        return count == 3
    }

    private static func utf8StartsWithPair(
        _ utf8: String.UTF8View,
        start: String.Index,
        end: String.Index,
        b0: UInt8,
        b1: UInt8
    ) -> Bool {
        guard start < end, utf8[start] == b0 else { return false }
        let n1 = utf8.index(after: start)
        return n1 < end && utf8[n1] == b1
    }

    private static func utf8EqualsPair(
        _ utf8: String.UTF8View,
        start: String.Index,
        end: String.Index,
        b0: UInt8,
        b1: UInt8
    ) -> Bool {
        guard start < end, utf8[start] == b0 else { return false }
        let n1 = utf8.index(after: start)
        guard n1 < end, utf8[n1] == b1 else { return false }
        return utf8.index(after: n1) == end
    }

    private static func utf8EndsWith(
        _ utf8: String.UTF8View,
        start: String.Index,
        end: String.Index,
        b0: UInt8,
        b1: UInt8
    ) -> Bool {
        guard end > start else { return false }
        let p1 = utf8.index(before: end)
        guard p1 > start, utf8[p1] == b1 else { return false }
        let p0 = utf8.index(before: p1)
        return utf8[p0] == b0
    }

    private static func utf8MatchesClosingDoubleDollar(
        _ utf8: String.UTF8View,
        start: String.Index,
        end: String.Index
    ) -> Bool {
        guard end > start else { return false }
        let p1 = utf8.index(before: end)
        guard p1 > start, utf8[p1] == 0x24 else { return false }
        let p0 = utf8.index(before: p1)
        guard utf8[p0] == 0x24 else { return false }
        if p0 == start { return true }
        let before = utf8.index(before: p0)
        return utf8[before] != 0x5C // not "\$$"
    }

    private static func utf8ContainsPair(
        _ utf8: String.UTF8View,
        start: String.Index,
        end: String.Index,
        b0: UInt8,
        b1: UInt8
    ) -> Bool {
        var idx = start
        while idx < end {
            if utf8[idx] == b0 {
                let next = utf8.index(after: idx)
                if next < end && utf8[next] == b1 {
                    return true
                }
            }
            idx = utf8.index(after: idx)
        }
        return false
    }

    private static func hasNonSpaceContent(_ text: String) -> Bool {
        let utf8 = text.utf8
        let (s, e) = utf8TrimSpaces(text, from: utf8.startIndex, to: utf8.endIndex)
        return s < e
    }

    /// A line holding only a block marker so far: `#`, `-`, `>`, `1.`, `|`, `$$`, `\[`, a backtick or two.
    private static func isMarkerOnlyUTF8(
        _ utf8: String.UTF8View,
        start: String.Index,
        end: String.Index
    ) -> Bool {
        guard start < end else { return false }
        if utf8EqualsPair(utf8, start: start, end: end, b0: 0x24, b1: 0x24)
            || utf8EqualsPair(utf8, start: start, end: end, b0: 0x5C, b1: 0x5B) {
            return true
        }
        var allMarkers = true
        var allDigitsBeforeDot = true
        var count = 0
        var lastByte: UInt8 = 0
        var idx = start
        while idx < end {
            let b = utf8[idx]
            count += 1
            lastByte = b
            switch b {
            case 0x23, 0x2D, 0x3E, 0x2A, 0x2B, 0x7C, 0x60, 0x20: // # - > * + | ` space
                break
            default:
                allMarkers = false
            }
            let next = utf8.index(after: idx)
            if next < end {
                if !(b >= 0x30 && b <= 0x39) {
                    allDigitsBeforeDot = false
                }
            }
            idx = next
        }
        if allMarkers { return true }
        if lastByte == 0x2E && allDigitsBeforeDot && count <= 4 { return true }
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
