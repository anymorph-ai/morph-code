import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Shared zero-allocation UTF-8 `memmem` multi-term search, prominence scoring, FNV-1a 64-bit hashing,
/// and contextual snippet utilities for catalog indexes.
public enum MorphCatalogSearch {
    /// A single lowercased whitespace-delimited search term paired with its UTF-8 byte buffer for `memmem`.
    public struct QueryTerm: Hashable, Sendable {
        public let text: String
        public let utf8Bytes: [UInt8]

        public init(_ lowercasedTerm: String) {
            self.text = lowercasedTerm
            self.utf8Bytes = Array(lowercasedTerm.utf8)
        }
    }

    /// Pre-parsed multi-term query ready for repeated zero-allocation UTF-8 scans across catalog entries.
    public struct ParsedQuery: Equatable, Sendable {
        public let terms: [QueryTerm]
        public let normalized: String
        public let normalizedUTF8: [UInt8]

        public var isEmpty: Bool { terms.isEmpty }

        public init(_ rawQuery: String) {
            let lowerTerms = rawQuery
                .lowercased()
                .split(whereSeparator: \.isWhitespace)
                .map(String.init)
            self.terms = lowerTerms.map(QueryTerm.init)
            let joined = lowerTerms.joined(separator: " ")
            self.normalized = joined
            self.normalizedUTF8 = Array(joined.utf8)
        }
    }

    // MARK: - Fast UTF-8 Substring Search (`memmem`)

    @inline(__always)
    public static func containsUTF8(needle: [UInt8], fallback: String, in haystack: String) -> Bool {
        utf8Offset(of: needle, fallback: fallback, in: haystack) != nil
    }

    @inline(__always)
    public static func containsUTF8(_ term: QueryTerm, in haystack: String) -> Bool {
        utf8Offset(of: term.utf8Bytes, fallback: term.text, in: haystack) != nil
    }

    @inline(__always)
    public static func utf8Offset(of term: QueryTerm, in haystack: String) -> Int? {
        utf8Offset(of: term.utf8Bytes, fallback: term.text, in: haystack)
    }

    /// Returns the UTF-8 byte offset of `needle` inside `haystack` using C `memmem` over contiguous UTF-8 storage,
    /// falling back to `String.range(of:)` for non-contiguous bridged NSStrings.
    public static func utf8Offset(of needle: [UInt8], fallback: String, in haystack: String) -> Int? {
        guard !needle.isEmpty else { return 0 }
        guard haystack.utf8.count >= needle.count else { return nil }
        if let fastResult = haystack.utf8.withContiguousStorageIfAvailable({ hayBuf -> Int? in
            guard let hayBase = hayBuf.baseAddress else { return nil }
            return needle.withUnsafeBufferPointer { needleBuf -> Int? in
                guard let needleBase = needleBuf.baseAddress else { return nil }
                guard let ptr = memmem(hayBase, hayBuf.count, needleBase, needleBuf.count) else {
                    return nil
                }
                return UnsafeRawPointer(ptr) - UnsafeRawPointer(hayBase)
            }
        }) {
            return fastResult
        }
        guard let range = haystack.range(of: fallback) else { return nil }
        return haystack.utf8.distance(from: haystack.startIndex, to: range.lowerBound)
    }

    // MARK: - Prominence Scoring

    /// Full-query prominence bonus on one or two pre-lowercased primary title fields:
    /// exact (`+1000`) > prefix (`+600`) > contains (`+350`).
    @inline(__always)
    public static func prominenceBonus(
        for query: ParsedQuery,
        primary lowerPrimary: String,
        secondary lowerSecondary: String? = nil
    ) -> Int {
        guard !query.isEmpty else { return 0 }
        let normalized = query.normalized
        let bytes = query.normalizedUTF8
        if lowerPrimary == normalized || (lowerSecondary != nil && lowerSecondary == normalized) {
            return 1000
        }
        if lowerPrimary.hasPrefix(normalized) || (lowerSecondary?.hasPrefix(normalized) == true) {
            return 600
        }
        if containsUTF8(needle: bytes, fallback: normalized, in: lowerPrimary)
            || (lowerSecondary.map { containsUTF8(needle: bytes, fallback: normalized, in: $0) } == true) {
            return 350
        }
        return 0
    }

    // MARK: - Fast Non-Cryptographic Digest (FNV-1a 64-bit)

    public static let fnv1a64OffsetBasis: UInt64 = 0xcbf29ce484222325
    public static let fnv1a64Prime: UInt64 = 0x100000001b3

    /// Computes a deterministic 64-bit FNV-1a hash directly over a string's UTF-8 bytes without heap allocation.
    @inline(__always)
    public static func fnv1a64(_ text: String, seed: UInt64 = fnv1a64OffsetBasis) -> UInt64 {
        if let fast = text.utf8.withContiguousStorageIfAvailable({ buf -> UInt64 in
            var hash = seed
            for byte in buf {
                hash ^= UInt64(byte)
                hash &*= fnv1a64Prime
            }
            return hash
        }) {
            return fast
        }
        var hash = seed
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= fnv1a64Prime
        }
        return hash
    }

    /// Mixes a 64-bit integer into a running FNV-1a 64-bit hash.
    @inline(__always)
    public static func fnv1a64Combine(_ hash: UInt64, value: UInt64) -> UInt64 {
        var h = hash
        var v = value
        for _ in 0..<8 {
            h ^= (v & 0xff)
            h &*= fnv1a64Prime
            v >>= 8
        }
        return h
    }

    // MARK: - Contextual Snippets & Markdown Stripping

    /// Extracts a ~`targetLength`-character single-line contextual snippet centered around a UTF-8 match offset.
    public static func buildContextualSnippet(
        rawText: String,
        lowerText: String,
        knownByteOffset: Int? = nil,
        knownTermByteCount: Int = 0,
        knownTerm: String? = nil,
        fallbackTerms: [QueryTerm] = [],
        fallbackText: String = "",
        stripMarkdownSyntax: Bool = true,
        targetLength: Int = 90,
        rawHalfWindowBytes: Int = 140
    ) -> String {
        var matchOffset = knownByteOffset
        var termByteCount = knownTermByteCount
        var matchedTerm = knownTerm

        if matchOffset == nil, !lowerText.isEmpty {
            for term in fallbackTerms {
                if let off = utf8Offset(of: term, in: lowerText) {
                    matchOffset = off
                    termByteCount = term.utf8Bytes.count
                    matchedTerm = term.text
                    break
                }
            }
        }

        guard let byteOffset = matchOffset, !rawText.isEmpty else {
            return fallbackText
        }

        let rawSlice: Substring
        let startsAtBeginning: Bool
        let endsAtEnd: Bool

        if rawText.utf8.count == lowerText.utf8.count {
            let totalBytes = rawText.utf8.count
            let startByte = max(0, byteOffset - rawHalfWindowBytes)
            let endByte = min(totalBytes, byteOffset + termByteCount + rawHalfWindowBytes)

            var startIdx = rawText.utf8.index(rawText.utf8.startIndex, offsetBy: startByte)
            while startIdx > rawText.startIndex && String.Index(startIdx, within: rawText) == nil {
                startIdx = rawText.utf8.index(before: startIdx)
            }
            var endIdx = rawText.utf8.index(rawText.utf8.startIndex, offsetBy: endByte)
            while endIdx < rawText.endIndex && String.Index(endIdx, within: rawText) == nil {
                endIdx = rawText.utf8.index(after: endIdx)
            }
            let safeStart = String.Index(startIdx, within: rawText) ?? rawText.startIndex
            let safeEnd = String.Index(endIdx, within: rawText) ?? rawText.endIndex
            rawSlice = rawText[safeStart..<safeEnd]
            startsAtBeginning = (safeStart == rawText.startIndex)
            endsAtEnd = (safeEnd == rawText.endIndex)
        } else if let matchedTerm,
                  let range = rawText.range(of: matchedTerm, options: [.caseInsensitive]) {
            let safeStart = rawText.index(range.lowerBound, offsetBy: -60, limitedBy: rawText.startIndex) ?? rawText.startIndex
            let safeEnd = rawText.index(range.upperBound, offsetBy: 90, limitedBy: rawText.endIndex) ?? rawText.endIndex
            rawSlice = rawText[safeStart..<safeEnd]
            startsAtBeginning = (safeStart == rawText.startIndex)
            endsAtEnd = (safeEnd == rawText.endIndex)
        } else {
            return fallbackText
        }

        let cleaned = stripMarkdownSyntax
            ? stripMarkdown(String(rawSlice))
            : collapseWhitespace(String(rawSlice))
        guard !cleaned.isEmpty else { return fallbackText }

        if cleaned.count <= targetLength {
            var out = cleaned
            if !startsAtBeginning { out = "…" + out }
            if !endsAtEnd { out += "…" }
            return out
        }

        let centerStart: String.Index
        let centerEnd: String.Index
        if let matchedTerm,
           let hitRange = cleaned.range(of: matchedTerm, options: [.caseInsensitive]) {
            let matchLen = cleaned.distance(from: hitRange.lowerBound, to: hitRange.upperBound)
            let beforeBudget = max(12, (targetLength - matchLen) / 2)
            var s = cleaned.index(hitRange.lowerBound, offsetBy: -beforeBudget, limitedBy: cleaned.startIndex) ?? cleaned.startIndex
            if s > cleaned.startIndex {
                let limit = cleaned.index(s, offsetBy: 12, limitedBy: hitRange.lowerBound) ?? hitRange.lowerBound
                if let ws = cleaned[s..<limit].firstIndex(where: \.isWhitespace) {
                    let afterWs = cleaned.index(after: ws)
                    if afterWs < hitRange.lowerBound {
                        s = afterWs
                    }
                }
            }
            var e = cleaned.index(s, offsetBy: targetLength, limitedBy: cleaned.endIndex) ?? cleaned.endIndex
            if e < cleaned.endIndex {
                let backLimit = cleaned.index(e, offsetBy: -12, limitedBy: hitRange.upperBound) ?? hitRange.upperBound
                if let ws = cleaned[backLimit..<e].lastIndex(where: \.isWhitespace), ws > hitRange.upperBound {
                    e = ws
                }
            }
            centerStart = s
            centerEnd = e
        } else {
            centerStart = cleaned.startIndex
            centerEnd = cleaned.index(cleaned.startIndex, offsetBy: targetLength, limitedBy: cleaned.endIndex) ?? cleaned.endIndex
        }

        var snippet = String(cleaned[centerStart..<centerEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !snippet.isEmpty else { return fallbackText }
        if !startsAtBeginning || centerStart > cleaned.startIndex {
            snippet = "…" + snippet
        }
        if !endsAtEnd || centerEnd < cleaned.endIndex {
            snippet += "…"
        }
        return snippet
    }

    /// Collapses arbitrary runs of whitespace/newlines into single spaces and trims ends.
    public static func collapseWhitespace(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var out = ""
        out.reserveCapacity(min(raw.count, 256))
        var lastWasSpace = true
        for ch in raw {
            if ch.isWhitespace {
                if !lastWasSpace {
                    out.append(" ")
                    lastWasSpace = true
                }
            } else {
                out.append(ch)
                lastWasSpace = false
            }
        }
        if out.last == " " {
            out.removeLast()
        }
        return out
    }

    /// Strips Markdown syntax (headings, quotes, bullets, links/images, emphasis, inline code, tables)
    /// and collapses whitespace so excerpts and search snippets read as crisp single-line plain text.
    public static func stripMarkdown(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let chars = Array(raw)
        let count = chars.count
        var out = ""
        out.reserveCapacity(min(count, 256))
        var i = 0
        var atLineStart = true
        var lastWasSpace = true

        func appendSpaceIfNeeded() {
            if !lastWasSpace {
                out.append(" ")
                lastWasSpace = true
            }
        }

        while i < count {
            let c = chars[i]

            if c == "\n" || c == "\r" {
                atLineStart = true
                appendSpaceIfNeeded()
                i += 1
                continue
            }

            if atLineStart {
                if c == " " || c == "\t" {
                    i += 1
                    continue
                }
                if c == ">" {
                    i += 1
                    continue
                }
                if c == "#" {
                    var j = i
                    while j < count && chars[j] == "#" { j += 1 }
                    if j < count && (chars[j] == " " || chars[j] == "\t") {
                        i = j + 1
                        continue
                    }
                }
                if (c == "-" || c == "*" || c == "+"),
                   i + 1 < count,
                   (chars[i + 1] == " " || chars[i + 1] == "\t") {
                    i += 2
                    continue
                }
                atLineStart = false
            }

            if c == ">",
               i > 0 && chars[i - 1].isWhitespace,
               i + 1 < count && chars[i + 1].isWhitespace {
                appendSpaceIfNeeded()
                i += 1
                continue
            }

            if c == "!", i + 1 < count, chars[i + 1] == "[" {
                if let (label, nextIdx) = parseMarkdownBracketLink(chars, start: i + 1) {
                    for ch in label {
                        if ch.isWhitespace {
                            appendSpaceIfNeeded()
                        } else if ch != "*" && ch != "`" && ch != "~" {
                            out.append(ch)
                            lastWasSpace = false
                        }
                    }
                    i = nextIdx
                    continue
                }
            }
            if c == "[" {
                if let (label, nextIdx) = parseMarkdownBracketLink(chars, start: i) {
                    for ch in label {
                        if ch.isWhitespace {
                            appendSpaceIfNeeded()
                        } else if ch != "*" && ch != "`" && ch != "~" {
                            out.append(ch)
                            lastWasSpace = false
                        }
                    }
                    i = nextIdx
                    continue
                }
            }

            if c == "`" || c == "*" || c == "~" {
                i += 1
                continue
            }
            if c == "_", i + 1 < count, chars[i + 1] == "_" {
                i += 2
                continue
            }
            if c == "|" {
                appendSpaceIfNeeded()
                i += 1
                continue
            }

            if c.isWhitespace {
                appendSpaceIfNeeded()
            } else {
                out.append(c)
                lastWasSpace = false
            }
            i += 1
        }

        if out.last == " " {
            out.removeLast()
        }
        return out
    }

    private static func parseMarkdownBracketLink(_ chars: [Character], start: Int) -> (label: ArraySlice<Character>, nextIndex: Int)? {
        let count = chars.count
        guard start < count, chars[start] == "[" else { return nil }
        var j = start + 1
        var depth = 1
        while j < count && chars[j] != "\n" {
            if chars[j] == "\\" && j + 1 < count {
                j += 2
                continue
            }
            if chars[j] == "[" {
                depth += 1
            } else if chars[j] == "]" {
                depth -= 1
                if depth == 0 {
                    break
                }
            }
            j += 1
        }
        guard j < count, chars[j] == "]", j + 1 < count, chars[j + 1] == "(" else {
            return nil
        }
        let labelSlice = chars[(start + 1)..<j]
        var k = j + 2
        var parenDepth = 1
        while k < count && chars[k] != "\n" {
            if chars[k] == "\\" && k + 1 < count {
                k += 2
                continue
            }
            if chars[k] == "(" {
                parenDepth += 1
            } else if chars[k] == ")" {
                parenDepth -= 1
                if parenDepth == 0 {
                    return (labelSlice, k + 1)
                }
            }
            k += 1
        }
        return nil
    }
}
