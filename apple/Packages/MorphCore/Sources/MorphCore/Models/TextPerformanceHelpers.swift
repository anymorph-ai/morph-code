import Foundation

public extension String {
    /// Byte-exact equality that skips Unicode NFD/NFC normalization (`_stringCompareSlow`) on large
    /// non-ASCII (e.g. Korean/CJK) drafts AND stays O(1) on foreign `NSString`-backed strings bridged from
    /// `NSTextView` / `UITextView` (avoiding `.utf8.count` O(N) scans across `NSBigMutableString`).
    func isByteEqual(to other: String) -> Bool {
        if let fastResult: Bool = utf8.withContiguousStorageIfAvailable({ a in
            other.utf8.withContiguousStorageIfAvailable { b in
                guard a.count == b.count else { return false }
                if a.count == 0 { return true }
                guard let aPtr = a.baseAddress, let bPtr = b.baseAddress else { return true }
                if aPtr == bPtr { return true }
                return memcmp(aPtr, bPtr, a.count) == 0
            }
        }) ?? nil {
            return fastResult
        }
        // Foreign NSString-backed path (e.g. bridged directly from NSTextView.string / UITextView.text):
        // O(1) pointer identity & UTF-16 length check, then CoreFoundation literal UTF-16 memcmp (no NFD/NFC).
        let nsSelf = self as NSString
        let nsOther = other as NSString
        if nsSelf === nsOther { return true }
        if nsSelf.length != nsOther.length { return false }
        if nsSelf.length == 0 { return true }
        return nsSelf.isEqual(to: other)
    }

    /// Deterministic 64-bit FNV-1a hash directly over the string's UTF-8 bytes without heap allocation or Unicode normalization.
    func fnv1a64UTF8() -> UInt64 {
        let offsetBasis: UInt64 = 0xcbf29ce484222325
        let prime: UInt64 = 0x100000001b3
        if let fast = utf8.withContiguousStorageIfAvailable({ buf -> UInt64 in
            var hash = offsetBasis
            for byte in buf {
                hash ^= UInt64(byte)
                hash &*= prime
            }
            return hash
        }) {
            return fast
        }
        var hash = offsetBasis
        for byte in utf8 {
            hash ^= UInt64(byte)
            hash &*= prime
        }
        return hash
    }

    /// Checks whether the string contains any non-whitespace character without bridging to `NSString`
    /// or allocating a trimmed copy. Runs in O(1) best-case time on non-empty text.
    var hasNonWhitespaceContent: Bool {
        let utf8View = utf8
        var idx = utf8View.startIndex
        let end = utf8View.endIndex
        while idx < end {
            let byte = utf8View[idx]
            if byte >= 0x80 {
                let scalarStart = idx.samePosition(in: unicodeScalars) ?? unicodeScalars.startIndex
                for scalar in unicodeScalars[scalarStart...] {
                    if !scalar.properties.isWhitespace {
                        return true
                    }
                }
                return false
            }
            if byte != 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D && byte != 0x0B && byte != 0x0C {
                return true
            }
            idx = utf8View.index(after: idx)
        }
        return false
    }
}

/// Dictionary/cache key that hashes and compares Swift strings by exact UTF-8 bytes rather than Unicode NFD/NFC
/// canonical equivalence, avoiding `_stringCompareSlow` and repeated full-string hashing on CJK/Korean payloads.
public struct ByteExactKey: Hashable, Sendable {
    public static let defaultMaxExactBytes = 32 * 1024

    public let utf8Hash: UInt64
    public let utf8Count: Int
    public let exact: String?

    public init(_ string: String, maxExactBytes: Int = ByteExactKey.defaultMaxExactBytes) {
        let offsetBasis: UInt64 = 0xcbf29ce484222325
        let prime: UInt64 = 0x100000001b3
        let (hash, count): (UInt64, Int) = string.utf8.withContiguousStorageIfAvailable { buf -> (UInt64, Int) in
            var h = offsetBasis
            for byte in buf {
                h ^= UInt64(byte)
                h &*= prime
            }
            return (h, buf.count)
        } ?? {
            var h = offsetBasis
            var n = 0
            for byte in string.utf8 {
                h ^= UInt64(byte)
                h &*= prime
                n += 1
            }
            return (h, n)
        }()
        self.utf8Hash = hash
        self.utf8Count = count
        self.exact = count <= maxExactBytes ? string : nil
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(utf8Hash)
        hasher.combine(utf8Count)
    }

    public static func == (lhs: ByteExactKey, rhs: ByteExactKey) -> Bool {
        guard lhs.utf8Hash == rhs.utf8Hash && lhs.utf8Count == rhs.utf8Count else {
            return false
        }
        if let a = lhs.exact, let b = rhs.exact {
            return a.isByteEqual(to: b)
        }
        return lhs.exact == nil && rhs.exact == nil
    }
}

/// Pure, allocation-free helpers for sizing and handling large text pastes in iOS and macOS composers.
public enum ComposerTextMetrics {
    /// Returns `true` as soon as `text` has at least `maxLines` newline characters (`\n`), meaning the
    /// field already reaches or exceeds `maxLines` visual lines even before wrapping.
    /// Scans UTF-8 bytes directly and stops immediately on the `maxLines`-th newline.
    public static func exceedsLineCount(_ text: String, maxLines: Int) -> Bool {
        guard maxLines > 0, !text.isEmpty else { return false }
        var newlines = 0
        for byte in text.utf8 where byte == 0x0A {
            newlines += 1
            if newlines >= maxLines {
                return true
            }
        }
        return false
    }

    /// Returns `true` when `text` contains at least `maxLines` newline (`0x0A`) UTF-16 code units,
    /// without copying `NSMutableString` into a Swift `String`.
    public static func nsStringExceedsLineCount(_ text: NSString, maxLines: Int) -> Bool {
        guard maxLines > 0 else { return false }
        let total = text.length
        guard total > 0 else { return false }
        var newlines = 0
        var searchLocation = 0
        while searchLocation < total {
            let found = text.range(
                of: "\n",
                options: [],
                range: NSRange(location: searchLocation, length: total - searchLocation)
            )
            if found.location == NSNotFound {
                return false
            }
            newlines += 1
            if newlines >= maxLines {
                return true
            }
            searchLocation = found.location + 1
        }
        return false
    }

    /// Computes a safe UTF-16 prefix length that is guaranteed to fill at least `maxLines + 2` wrapped lines
    /// at `availableWidth`, so composer height measurement never lays out 100KB+ single-line pastes in full.
    public static func boundedMeasurementUTF16Length(
        totalUTF16Length: Int,
        availableWidth: Double,
        maxLines: Int,
        minCharWidth: Double = 3.5
    ) -> Int {
        guard totalUTF16Length > 0 else { return 0 }
        let safeWidth = max(120, availableWidth)
        let safeLines = max(1, maxLines) + 2
        let charsPerLine = max(40, Int(ceil(safeWidth / max(2.0, minCharWidth))))
        let cap = max(1024, charsPerLine * safeLines)
        return min(totalUTF16Length, cap)
    }

    /// Returns a bounded `Substring` prefix sufficient to measure up to `maxLines` visual lines at `availableWidth`.
    public static func boundedMeasurementPrefix(
        _ text: String,
        availableWidth: Double,
        maxLines: Int,
        minCharWidth: Double = 3.5
    ) -> Substring {
        let totalUTF16 = text.utf16.count
        let cap = boundedMeasurementUTF16Length(
            totalUTF16Length: totalUTF16,
            availableWidth: availableWidth,
            maxLines: maxLines,
            minCharWidth: minCharWidth
        )
        guard cap < totalUTF16 else { return text[...] }
        let endIdx = text.utf16.index(text.utf16.startIndex, offsetBy: cap)
        let scalarSafeEnd = endIdx.samePosition(in: text)
            ?? text.index(before: text.utf16.index(after: endIdx).samePosition(in: text) ?? text.endIndex)
        return text[..<scalarSafeEnd]
    }

    /// Returns a bounded `NSString` prefix (respecting UTF-16 surrogate pairs) for offscreen layout sizing.
    public static func boundedMeasurementPrefix(
        nsString: NSString,
        availableWidth: Double,
        maxLines: Int,
        minCharWidth: Double = 3.5
    ) -> String {
        let total = nsString.length
        let cap = boundedMeasurementUTF16Length(
            totalUTF16Length: total,
            availableWidth: availableWidth,
            maxLines: maxLines,
            minCharWidth: minCharWidth
        )
        guard cap < total else { return nsString as String }
        let safeRange = nsString.rangeOfComposedCharacterSequence(at: max(0, cap - 1))
        let end = min(total, safeRange.location + safeRange.length)
        return nsString.substring(to: end)
    }

    /// Zero-allocation newline check inside a UTF-16 slice of an `NSString`.
    public static func utf16RangeContainsNewline(_ text: NSString, location: Int, length: Int) -> Bool {
        let total = text.length
        let clampedLoc = max(0, min(location, total))
        let clampedLen = max(0, min(length, total - clampedLoc))
        guard clampedLen > 0 else { return false }
        return text.range(of: "\n", options: [], range: NSRange(location: clampedLoc, length: clampedLen)).location != NSNotFound
    }

    /// Sanitizes single-line search/find queries by collapsing newlines and capping pasted length.
    public static func sanitizedSingleLineQuery(_ raw: String, maxLength: Int = 500) -> String {
        guard !raw.isEmpty, maxLength > 0 else { return "" }
        let needsWork = raw.utf8.count > maxLength || raw.utf8.contains(0x0A) || raw.utf8.contains(0x0D)
        if !needsWork {
            return raw
        }
        var out = ""
        out.reserveCapacity(min(raw.utf8.count, maxLength))
        var count = 0
        var lastWasSpace = false
        for ch in raw {
            if count >= maxLength { break }
            if ch.isNewline {
                if !lastWasSpace && count > 0 {
                    out.append(" ")
                    count += 1
                    lastWasSpace = true
                }
            } else {
                out.append(ch)
                count += 1
                lastWasSpace = (ch == " ")
            }
        }
        return out
    }
}

/// Summarizes long pasted prompts or chat messages into a collapsed preview without allocating or laying out
/// tens of thousands of characters upfront.
public enum LongTextPreview {
    public struct Summary: Equatable, Sendable {
        public let isTruncated: Bool
        public let previewText: String
        public let totalLines: Int
        public let totalCharacters: Int

        public init(isTruncated: Bool, previewText: String, totalLines: Int, totalCharacters: Int) {
            self.isTruncated = isTruncated
            self.previewText = previewText
            self.totalLines = totalLines
            self.totalCharacters = totalCharacters
        }
    }

    public static func summarize(
        _ text: String,
        maxLines: Int = 14,
        maxCharacters: Int = 1_200
    ) -> Summary {
        guard !text.isEmpty else {
            return Summary(isTruncated: false, previewText: "", totalLines: 0, totalCharacters: 0)
        }
        // Fast path: short ASCII/UTF-8 text that cannot exceed either limit.
        if text.utf8.count <= maxCharacters {
            var lineCount = 1
            var cutByteOffset: Int? = nil
            var offset = 0
            for byte in text.utf8 {
                if byte == 0x0A {
                    if lineCount == maxLines && cutByteOffset == nil {
                        cutByteOffset = offset
                    }
                    lineCount += 1
                }
                offset += 1
            }
            if lineCount <= maxLines {
                return Summary(
                    isTruncated: false,
                    previewText: text,
                    totalLines: lineCount,
                    totalCharacters: text.count
                )
            }
            if let cut = cutByteOffset {
                var effectiveCut = cut
                if effectiveCut > 0 {
                    let prevIdx = text.utf8.index(text.utf8.startIndex, offsetBy: effectiveCut - 1)
                    if text.utf8[prevIdx] == 0x0D {
                        effectiveCut -= 1
                    }
                }
                let idx = text.utf8.index(text.utf8.startIndex, offsetBy: effectiveCut)
                return Summary(
                    isTruncated: true,
                    previewText: String(text[..<idx]),
                    totalLines: lineCount,
                    totalCharacters: text.count
                )
            }
        }

        // General path for large text: find preview cutoff in at most `maxCharacters` steps, then count
        // remaining lines via fast UTF-8 byte scan without touching Character grapheme iteration for the rest.
        var linesSoFar = 1
        var charsSoFar = 0
        var previewEnd: String.Index? = nil
        var idx = text.startIndex

        while idx < text.endIndex {
            let ch = text[idx]
            if ch.isNewline {
                if linesSoFar >= maxLines {
                    previewEnd = idx
                    break
                }
                linesSoFar += 1
            }
            charsSoFar += 1
            let nextIdx = text.index(after: idx)
            if charsSoFar >= maxCharacters {
                previewEnd = nextIdx
                break
            }
            idx = nextIdx
        }

        guard let cutIndex = previewEnd, cutIndex < text.endIndex else {
            return Summary(
                isTruncated: false,
                previewText: text,
                totalLines: linesSoFar,
                totalCharacters: charsSoFar
            )
        }

        // Trim back slightly to a clean word/line boundary when truncated mid-line.
        var cleanCut = cutIndex
        if text[cutIndex] != "\n" {
            let searchWindowStart = text.index(cleanCut, offsetBy: -min(80, charsSoFar), limitedBy: text.startIndex) ?? text.startIndex
            var scan = cleanCut
            while scan > searchWindowStart {
                scan = text.index(before: scan)
                let c = text[scan]
                if c == "\n" || c == " " {
                    cleanCut = scan
                    break
                }
            }
        }

        // Count remaining lines and characters in a single UTF-8 pass over the suffix.
        var totalLines = linesSoFar
        var remainingBytes = 0
        var scalars = 0
        var needsGraphemeCount = false
        for byte in text.utf8[cutIndex...] {
            remainingBytes += 1
            if byte == 0x0A {
                totalLines += 1
            }
            if (byte & 0xC0) != 0x80 {
                scalars += 1
            }
            if byte >= 0x80 || byte == 0x0D {
                needsGraphemeCount = true
            }
        }
        let totalCharacters: Int
        if needsGraphemeCount && remainingBytes <= 32_768 {
            totalCharacters = charsSoFar + text[cutIndex...].count
        } else {
            totalCharacters = charsSoFar + scalars
        }

        return Summary(
            isTruncated: true,
            previewText: String(text[..<cleanCut]),
            totalLines: totalLines,
            totalCharacters: totalCharacters
        )
    }
}
