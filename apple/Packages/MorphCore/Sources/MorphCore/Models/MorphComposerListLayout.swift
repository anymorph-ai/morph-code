import Foundation

/// Which lines of a plain-text composer read as Markdown list items and how deep each sits, so the field can draw
/// them as a list (a circle for `-`, a medium number for `1.`, a hanging indent per level) while the text stays
/// Markdown. An item has spaces before its marker and exactly one space after it: `-    return x` in a pasted diff
/// keeps its dash. Lines in fenced code are never items. Positions are UTF-16 offsets.
public enum MorphComposerListLayout {
    public struct Item: Equatable, Sendable {
        public enum Marker: Equatable, Sendable {
            case bullet
            case number
        }

        public let marker: Marker
        /// 0 for a top-level item, 1 for an item under it, and so on.
        public let depth: Int
        /// The line without its line break.
        public let line: NSRange
        /// The spaces before the marker.
        public let indent: NSRange
        /// `-`, `*`, `+`, `12.` or `3)`.
        public let markerRange: NSRange
        /// The space after the marker.
        public let space: NSRange
        /// `[ ]` or `[x]` with the space after it, on a task item.
        public let task: NSRange?
    }

    /// The text to restyle after an edit in `edited`: the edited lines grown to the whole lists around them, or
    /// everything from there to the end when the edit may have opened or closed a code fence.
    public static func restyleRange(in text: String, edited: NSRange, fenceMayHaveChanged: Bool) -> NSRange {
        let ns = text as NSString
        let length = ns.length
        let location = min(max(edited.location, 0), length)
        let clamped = NSRange(location: location, length: min(max(edited.length, 0), length - location))
        let lines = ns.lineRange(for: clamped)
        var start = lines.location
        while start > 0 {
            let previous = ns.lineRange(for: NSRange(location: start - 1, length: 0))
            guard isListLine(ns, previous) else { break }
            start = previous.location
        }
        if fenceMayHaveChanged || containsFenceLine(ns, lines) {
            return NSRange(location: start, length: length - start)
        }
        var end = NSMaxRange(lines)
        while end < length {
            let next = ns.lineRange(for: NSRange(location: end, length: 0))
            guard isListLine(ns, next) else { break }
            end = NSMaxRange(next)
        }
        return NSRange(location: start, length: end - start)
    }

    /// The list items on the lines in `range`, which should start where a list starts (as `restyleRange` does) so
    /// the depths count from its first item.
    public static func items(in text: String, range: NSRange) -> [Item] {
        let ns = text as NSString
        let end = min(NSMaxRange(range), ns.length)
        let lines = lineRanges(ns, from: min(max(range.location, 0), ns.length), to: end)
        guard lines.contains(where: { startsLikeAnItem(ns, $0) }) else { return [] }

        var fence = openFence(ns, before: lines.first?.location ?? 0)
        var ancestors: [Int] = []
        var items: [Item] = []
        for line in lines {
            guard let first = firstNonBlank(ns, line) else {
                ancestors.removeAll()
                continue
            }
            if let opener = fenceOpener(ns, line, firstNonBlank: first) {
                if fence == nil {
                    fence = opener
                } else if fence == opener {
                    fence = nil
                }
                ancestors.removeAll()
                continue
            }
            guard fence == nil else { continue }
            let text = ns.substring(with: line)
            guard let marker = ListMarker(text) else {
                if first == line.location {
                    ancestors.removeAll()
                }
                continue
            }
            let column = marker.column
            while let last = ancestors.last, last >= column {
                ancestors.removeLast()
            }
            let depth = ancestors.count
            ancestors.append(column)
            guard !marker.indent.contains("\t"), marker.spacing == " " else { continue }

            let indent = NSRange(location: line.location, length: marker.indent.utf16.count)
            let markerRange = NSRange(location: NSMaxRange(indent), length: marker.markerText.utf16.count)
            let space = NSRange(location: NSMaxRange(markerRange), length: 1)
            let task = marker.task.map { NSRange(location: NSMaxRange(space), length: $0.utf16.count) }
            items.append(Item(
                marker: marker.bullet == nil ? .number : .bullet,
                depth: depth,
                line: line,
                indent: indent,
                markerRange: markerRange,
                space: space,
                task: task
            ))
        }
        return items
    }

    // MARK: Lines

    private static let space = unichar(0x20)
    private static let tab = unichar(0x09)

    /// The lines from the one holding `start` through the one holding `end - 1`, without their line breaks.
    private static func lineRanges(_ ns: NSString, from start: Int, to end: Int) -> [NSRange] {
        var lines: [NSRange] = []
        var location = start
        repeat {
            var lineStart = 0
            var lineEnd = 0
            var contentsEnd = 0
            ns.getLineStart(&lineStart, end: &lineEnd, contentsEnd: &contentsEnd, for: NSRange(location: location, length: 0))
            lines.append(NSRange(location: lineStart, length: contentsEnd - lineStart))
            guard lineEnd > location else { break }
            location = lineEnd
        } while location < end
        return lines
    }

    private static func firstNonBlank(_ ns: NSString, _ line: NSRange) -> Int? {
        var index = line.location
        while index < NSMaxRange(line) {
            let ch = ns.character(at: index)
            if ch != space && ch != tab {
                return index
            }
            index += 1
        }
        return nil
    }

    /// Whether the line opens the way a list item does, before the full check: a bullet or a digit first.
    private static func startsLikeAnItem(_ ns: NSString, _ line: NSRange) -> Bool {
        guard let first = firstNonBlank(ns, line) else { return false }
        let ch = ns.character(at: first)
        return ch == 0x2D || ch == 0x2A || ch == 0x2B || (0x30...0x39).contains(ch)
    }

    /// A line in a list: an item, or an indented line under one.
    private static func isListLine(_ ns: NSString, _ lineWithBreak: NSRange) -> Bool {
        var start = 0
        var end = 0
        var contentsEnd = 0
        ns.getLineStart(&start, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: lineWithBreak.location, length: 0))
        let line = NSRange(location: start, length: contentsEnd - start)
        guard let first = firstNonBlank(ns, line) else { return false }
        if first > line.location {
            return true
        }
        return ListMarker(ns.substring(with: line)) != nil
    }

    /// Whether any line of `text` is a code fence, so an edit that adds or removes it changes every line below.
    public static func containsFenceLine(_ text: String) -> Bool {
        let ns = text as NSString
        return containsFenceLine(ns, NSRange(location: 0, length: ns.length))
    }

    private static func containsFenceLine(_ ns: NSString, _ range: NSRange) -> Bool {
        guard range.length > 0 else { return false }
        for line in lineRanges(ns, from: range.location, to: NSMaxRange(range)) {
            if let first = firstNonBlank(ns, line), fenceOpener(ns, line, firstNonBlank: first) != nil {
                return true
            }
        }
        return false
    }

    /// The fence character when the line is a code fence: up to three spaces, then three backticks or tildes.
    private static func fenceOpener(_ ns: NSString, _ line: NSRange, firstNonBlank first: Int) -> unichar? {
        guard first - line.location <= 3, NSMaxRange(line) - first >= 3 else { return nil }
        let ch = ns.character(at: first)
        guard ch == 0x60 || ch == 0x7E,
              ns.character(at: first + 1) == ch,
              ns.character(at: first + 2) == ch else { return nil }
        return ch
    }

    /// The fence open at `location`, from the fence lines above it. Finds them by searching for ``` and ~~~ rather
    /// than reading every line, so typing at the end of a long draft stays cheap.
    private static func openFence(_ ns: NSString, before location: Int) -> unichar? {
        guard location > 0 else { return nil }
        var fenceLines: [(start: Int, opener: unichar)] = []
        for marker in ["```", "~~~"] {
            var searchStart = 0
            var lastLine = -1
            while searchStart < location {
                let found = ns.range(of: marker, options: .literal, range: NSRange(location: searchStart, length: location - searchStart))
                guard found.location != NSNotFound else { break }
                searchStart = NSMaxRange(found)
                let lineWithBreak = ns.lineRange(for: NSRange(location: found.location, length: 0))
                guard lineWithBreak.location != lastLine, NSMaxRange(lineWithBreak) <= location else { continue }
                lastLine = lineWithBreak.location
                var start = 0
                var end = 0
                var contentsEnd = 0
                ns.getLineStart(&start, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: found.location, length: 0))
                let line = NSRange(location: start, length: contentsEnd - start)
                if let first = firstNonBlank(ns, line), let opener = fenceOpener(ns, line, firstNonBlank: first) {
                    fenceLines.append((start, opener))
                }
            }
        }
        var fence: unichar?
        for line in fenceLines.sorted(by: { $0.start < $1.start }) {
            if fence == nil {
                fence = line.opener
            } else if fence == line.opener {
                fence = nil
            }
        }
        return fence
    }
}
