import Foundation

/// Markdown list editing in a plain-text composer, the way Codex's composer edits lists: a line break in an item starts
/// the next item (an empty item lifts a level or ends the list), Tab nests items under the item above with their
/// children, Shift-Tab lifts them back out, and numbered items stay in sequence. Positions are UTF-16 offsets, as
/// `NSTextView` and `UITextView` count them. Each call returns nil when the caret is not on a list item, so the key
/// keeps doing what it did.
public enum MorphComposerListEditing {
    public struct Edit: Equatable, Sendable {
        /// The range of the original text to replace.
        public let range: NSRange
        public let replacement: String
        /// The selection after the edit, in the edited text.
        public let selection: NSRange

        /// False for a key the list takes without changing anything, such as Tab on the first item.
        public var changesText: Bool { range.length > 0 || !replacement.isEmpty }
    }

    /// O(current-line) pre-check before constructing `Document(text)` so pressing Shift-Return/Tab/Shift-Tab on
    /// ordinary prose lines inside large multi-thousand-line prompts returns `nil` immediately without splitting
    /// or scanning the entire document for fences.
    private static func currentLineMightBeListItem(_ text: String, at utf16Location: Int) -> Bool {
        guard !text.isEmpty else { return false }
        let ns = text as NSString
        let length = ns.length
        guard length > 0 else { return false }

        var start = 0
        var end = 0
        var contentEnd = 0
        if utf16Location >= length {
            ns.getLineStart(&start, end: &end, contentsEnd: &contentEnd, for: NSRange(location: length - 1, length: 0))
            // Trailing newline means `Document` appends an empty final line holding `location == length`.
            if end > contentEnd {
                return false
            }
        } else {
            let clamped = max(0, utf16Location)
            ns.getLineStart(&start, end: &end, contentsEnd: &contentEnd, for: NSRange(location: clamped, length: 0))
        }

        var i = start
        while i < contentEnd {
            let u = ns.character(at: i)
            if u == 0x20 || u == 0x09 {
                i += 1
            } else {
                break
            }
        }
        guard i < contentEnd else { return false }

        let first = ns.character(at: i)
        if first == 0x2D || first == 0x2A || first == 0x2B { // '-', '*', '+'
            i += 1
        } else if first >= 0x30 && first <= 0x39 { // '0'...'9'
            var digits = 0
            while i < contentEnd, digits < 9 {
                let d = ns.character(at: i)
                guard d >= 0x30 && d <= 0x39 else { break }
                digits += 1
                i += 1
            }
            // Reject 10+ digit runs (matching `ListMarker`'s `(1...9).contains(digits.count)`).
            guard i < contentEnd else { return false }
            let close = ns.character(at: i)
            guard close == 0x2E || close == 0x29 else { return false } // '.' or ')'
            i += 1
        } else {
            return false
        }

        guard i < contentEnd else { return false }
        let sep = ns.character(at: i)
        return sep == 0x20 || sep == 0x09
    }

    /// Shift-Return: the next item, or for an empty item a level up (top level: out of the list).
    public static func newline(in text: String, selection: NSRange) -> Edit? {
        guard selection.length == 0 else { return nil }
        guard currentLineMightBeListItem(text, at: selection.location) else { return nil }
        let doc = Document(text)
        let index = doc.lineIndex(at: selection.location)
        guard !doc.inFence[index], let marker = ListMarker(doc.text(index)) else { return nil }
        let caret = selection.location - doc.lines[index].start
        guard caret >= marker.contentStart else { return nil }
        let line = doc.text(index) as NSString
        let content = line.substring(from: marker.contentStart)

        if content.trimmingCharacters(in: .whitespaces).isEmpty {
            if marker.column > 0 {
                return outdent(doc, first: index, last: index, selection: selection)
            }
            let range = NSRange(location: doc.lines[index].start, length: line.length)
            return Edit(range: range, replacement: "", selection: NSRange(location: range.location, length: 0))
        }

        let block = doc.block(around: index)
        var region = doc.editLines(block)
        let local = index - block.lowerBound
        let before = line.substring(to: caret)
        let after = String(line.substring(from: caret).drop { $0 == " " || $0 == "\t" })
        let next = marker.continued()
        let terminator = region[local].terminator
        region[local] = EditLine(text: before, terminator: "\n")
        region.insert(EditLine(text: next.prefix + after, terminator: terminator), at: local + 1)
        renumber(&region)
        let anchor = Anchor(line: local + 1, offset: 0)
        return doc.edit(replacing: block, with: region, selection: (anchor, anchor))
    }

    /// Tab: nests the selected items under the item above, children included. Tab on an item with no item above
    /// returns an edit that changes nothing, so the key does nothing else either.
    public static func indent(in text: String, selection: NSRange) -> Edit? {
        guard currentLineMightBeListItem(text, at: selection.location) else { return nil }
        let doc = Document(text)
        guard let (first, last) = doc.selectedItems(selection),
              let marker = ListMarker(doc.text(first)) else { return nil }
        let block = doc.block(around: first)
        guard let sibling = doc.previousSibling(of: first, column: marker.column, in: block),
              let siblingMarker = ListMarker(doc.text(sibling)) else {
            return Edit(range: NSRange(location: selection.location, length: 0), replacement: "", selection: selection)
        }
        let newColumn = siblingMarker.contentColumn
        let delta = newColumn - marker.column
        let end = doc.subtreeEnd(after: last, column: marker.column, in: block)
        // The item joins the children already under the item above, or starts their list at 1.
        let joins = (sibling + 1..<first).contains { ListMarker(doc.text($0))?.column == newColumn }

        var region = doc.editLines(block)
        for index in first...end {
            region[index - block.lowerBound].shiftIndent(by: delta)
        }
        if !joins {
            region[first - block.lowerBound].restartNumbering()
        }
        renumber(&region)
        return doc.edit(replacing: block, with: region, selection: doc.anchors(selection, in: block))
    }

    /// Shift-Tab: lifts the selected items a level, children included, and the items after them on the old level
    /// become the last one's children. A top-level item leaves the list.
    public static func outdent(in text: String, selection: NSRange) -> Edit? {
        guard currentLineMightBeListItem(text, at: selection.location) else { return nil }
        let doc = Document(text)
        guard let (first, last) = doc.selectedItems(selection) else { return nil }
        return outdent(doc, first: first, last: last, selection: selection)
    }

    private static func outdent(_ doc: Document, first: Int, last: Int, selection: NSRange) -> Edit? {
        guard let marker = ListMarker(doc.text(first)) else { return nil }
        let block = doc.block(around: first)
        var region = doc.editLines(block)

        if marker.column == 0 {
            for index in first...last {
                let local = index - block.lowerBound
                if let item = ListMarker(region[local].text), item.column == 0 {
                    region[local].text = (region[local].text as NSString).substring(from: item.contentStart)
                }
            }
            return doc.edit(replacing: block, with: region, selection: doc.anchors(selection, in: block))
        }

        let parent = doc.parent(of: first, column: marker.column, in: block)
        let newColumn = parent.flatMap { ListMarker(doc.text($0))?.column } ?? 0
        let delta = newColumn - marker.column
        let end = doc.subtreeEnd(after: last, column: marker.column, in: block)
        for index in first...end {
            region[index - block.lowerBound].shiftIndent(by: delta)
        }

        // The items after them on the old level, up to the parent's next sibling, become the last item's children.
        var followers = end + 1
        while followers <= block.upperBound, doc.column(followers) >= marker.column {
            followers += 1
        }
        if followers > end + 1 {
            let lastMarker = ListMarker(region[last - block.lowerBound].text)
            let childColumn = lastMarker?.contentColumn ?? marker.column
            let shift = max(0, childColumn - marker.column)
            for index in end + 1..<followers {
                region[index - block.lowerBound].shiftIndent(by: shift)
            }
            region[end + 1 - block.lowerBound].restartNumbering()
        }
        renumber(&region)
        return doc.edit(replacing: block, with: region, selection: doc.anchors(selection, in: block))
    }

    // MARK: Numbering

    /// Keeps each run of numbered siblings in sequence from its first item's number.
    static func renumber(_ lines: inout [EditLine]) {
        struct Level {
            var column: Int
            var delimiter: Character?
            var number: Int
        }
        var stack: [Level] = []
        for index in lines.indices {
            guard let marker = ListMarker(lines[index].text) else {
                let text = lines[index].text
                if !text.allSatisfy({ $0 == " " || $0 == "\t" }), ListMarker.column(of: text) == 0 {
                    stack.removeAll()
                }
                continue
            }
            while let top = stack.last, top.column > marker.column {
                stack.removeLast()
            }
            let level = Level(column: marker.column, delimiter: marker.delimiter, number: marker.number ?? 0)
            guard let top = stack.last, top.column == marker.column else {
                stack.append(level)
                continue
            }
            if let delimiter = marker.delimiter, top.delimiter == delimiter {
                let next = top.number + 1
                if marker.number != next {
                    lines[index].text = marker.numbered(next, line: lines[index].text)
                }
                stack[stack.count - 1].number = next
            } else {
                stack[stack.count - 1] = level
            }
        }
    }
}

// MARK: - Lines

struct EditLine: Equatable {
    var text: String
    var terminator: String

    /// Moves the line `delta` columns right or left, rewriting its indent as spaces. Blank lines stay blank.
    mutating func shiftIndent(by delta: Int) {
        guard delta != 0, !text.allSatisfy({ $0 == " " || $0 == "\t" }) else { return }
        let indent = text.prefix { $0 == " " || $0 == "\t" }
        let column = max(0, ListMarker.column(of: text) + delta)
        text = String(repeating: " ", count: column) + text.dropFirst(indent.count)
    }

    /// Makes a numbered item the first of its list.
    mutating func restartNumbering() {
        if let marker = ListMarker(text), marker.number != nil, marker.number != 1 {
            text = marker.numbered(1, line: text)
        }
    }
}

/// Where a caret sits on a line, counted from the start of the line's text after its marker (negative inside the
/// indent or the marker), so it stays put when the indent or the number changes.
private struct Anchor {
    var line: Int
    var offset: Int
}

/// A list item's opening: indent, marker, spacing and an optional task box.
struct ListMarker {
    let indent: String
    let bullet: Character?
    let number: Int?
    let delimiter: Character?
    /// The marker as written: `-`, `12.`, `01)`.
    let markerText: String
    let spacing: String
    let task: String?

    init?(_ line: String) {
        var rest = Substring(line)
        let indent = rest.prefix { $0 == " " || $0 == "\t" }
        rest = rest.dropFirst(indent.count)
        var bullet: Character?
        var number: Int?
        var delimiter: Character?
        let markerText: String
        if let first = rest.first, "-*+".contains(first) {
            bullet = first
            markerText = String(first)
            rest = rest.dropFirst()
        } else {
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            guard (1...9).contains(digits.count), let value = Int(digits) else { return nil }
            rest = rest.dropFirst(digits.count)
            guard let close = rest.first, close == "." || close == ")" else { return nil }
            number = value
            delimiter = close
            markerText = String(digits) + String(close)
            rest = rest.dropFirst()
        }
        let spacing = rest.prefix { $0 == " " || $0 == "\t" }
        guard !spacing.isEmpty else { return nil }
        rest = rest.dropFirst(spacing.count)
        var task: String?
        if rest.count >= 3, rest.hasPrefix("["), ["[ ]", "[x]", "[X]"].contains(String(rest.prefix(3))) {
            let afterBox = rest.dropFirst(3)
            if afterBox.isEmpty || afterBox.first == " " || afterBox.first == "\t" {
                task = String(rest.prefix(3)) + String(afterBox.prefix { $0 == " " || $0 == "\t" })
            }
        }
        self.indent = String(indent)
        self.bullet = bullet
        self.number = number
        self.delimiter = delimiter
        self.markerText = markerText
        self.spacing = String(spacing)
        self.task = task
    }

    private init(
        indent: String,
        bullet: Character?,
        number: Int?,
        delimiter: Character?,
        spacing: String,
        task: String?
    ) {
        self.indent = indent
        self.bullet = bullet
        self.number = number
        self.delimiter = delimiter
        self.markerText = bullet.map { String($0) } ?? "\(number ?? 1)\(delimiter ?? ".")"
        self.spacing = spacing
        self.task = task
    }

    var prefix: String { indent + markerText + spacing + (task ?? "") }

    /// Where the item's text starts on its line, in UTF-16.
    var contentStart: Int { prefix.utf16.count }

    /// The column the marker sits at.
    var column: Int { Self.column(of: indent) }

    /// The column the item's text starts at, where its children's markers go.
    var contentColumn: Int { column + markerText.count + spacing.count + (task?.count ?? 0) }

    /// The next item's opening: the same indent and bullet or the next number, one space, an empty task box.
    func continued() -> ListMarker {
        ListMarker(
            indent: indent,
            bullet: bullet,
            number: number.map { $0 + 1 },
            delimiter: delimiter,
            spacing: " ",
            task: task == nil ? nil : "[ ] "
        )
    }

    /// The line with this item's number changed.
    func numbered(_ value: Int, line: String) -> String {
        let renumbered = ListMarker(
            indent: indent, bullet: bullet, number: value, delimiter: delimiter, spacing: spacing, task: task
        )
        return renumbered.prefix + (line as NSString).substring(from: contentStart)
    }

    /// The column a line's text starts at, with a tab running to the next multiple of 4.
    static func column(of text: String) -> Int {
        var column = 0
        for ch in text {
            if ch == " " {
                column += 1
            } else if ch == "\t" {
                column += 4 - column % 4
            } else {
                break
            }
        }
        return column
    }
}

// MARK: - Document

private struct Document {
    struct Line {
        let start: Int
        let contentEnd: Int
        let end: Int
    }

    let ns: NSString
    let lines: [Line]
    /// Whether each line is a fence or inside a fenced code block, where list keys type as usual.
    let inFence: [Bool]

    init(_ text: String) {
        ns = text as NSString
        var lines: [Line] = []
        var location = 0
        while location < ns.length {
            var start = 0
            var end = 0
            var contentEnd = 0
            ns.getLineStart(&start, end: &end, contentsEnd: &contentEnd, for: NSRange(location: location, length: 0))
            lines.append(Line(start: start, contentEnd: contentEnd, end: end))
            location = end
        }
        if lines.last.map({ $0.end > $0.contentEnd }) ?? true {
            lines.append(Line(start: ns.length, contentEnd: ns.length, end: ns.length))
        }
        self.lines = lines

        var inFence: [Bool] = []
        var fence: String?
        for line in lines {
            let text = ns.substring(with: NSRange(location: line.start, length: line.contentEnd - line.start))
            let trimmed = text.drop { $0 == " " }
            let opener = trimmed.hasPrefix("```") ? "```" : trimmed.hasPrefix("~~~") ? "~~~" : nil
            if let current = fence {
                inFence.append(true)
                if opener == current {
                    fence = nil
                }
            } else if let opener {
                inFence.append(true)
                fence = opener
            } else {
                inFence.append(false)
            }
        }
        self.inFence = inFence
    }

    func text(_ index: Int) -> String {
        ns.substring(with: NSRange(location: lines[index].start, length: lines[index].contentEnd - lines[index].start))
    }

    func column(_ index: Int) -> Int {
        ListMarker.column(of: text(index))
    }

    private func isBlank(_ index: Int) -> Bool {
        text(index).allSatisfy { $0 == " " || $0 == "\t" }
    }

    /// The line holding `location`.
    func lineIndex(at location: Int) -> Int {
        var low = 0
        var high = lines.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lines[mid].start <= location {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low
    }

    /// The lines of the list around `index`: items and indented lines, up to a blank line, an unindented line or a
    /// fence.
    func block(around index: Int) -> ClosedRange<Int> {
        func belongs(_ line: Int) -> Bool {
            !inFence[line] && !isBlank(line) && (ListMarker(text(line)) != nil || column(line) > 0)
        }
        var lower = index
        while lower > 0, belongs(lower - 1) {
            lower -= 1
        }
        var upper = index
        while upper + 1 < lines.count, belongs(upper + 1) {
            upper += 1
        }
        return lower...upper
    }

    /// The first and last lines the selection touches, when the first is a list item outside a fence. A selection
    /// ending at the start of a line leaves that line out.
    func selectedItems(_ selection: NSRange) -> (Int, Int)? {
        let first = lineIndex(at: selection.location)
        guard !inFence[first], ListMarker(text(first)) != nil else { return nil }
        var last = lineIndex(at: selection.location + selection.length)
        if selection.length > 0, last > first, lines[last].start == selection.location + selection.length {
            last -= 1
        }
        return (first, min(last, block(around: first).upperBound))
    }

    /// The item above on the same level, skipping its children; nil when the item is the first of its list.
    func previousSibling(of index: Int, column: Int, in block: ClosedRange<Int>) -> Int? {
        var line = index - 1
        while line >= block.lowerBound {
            let lineColumn = self.column(line)
            if lineColumn < column {
                return nil
            }
            if lineColumn == column, ListMarker(text(line)) != nil {
                return line
            }
            line -= 1
        }
        return nil
    }

    /// The item above on a shallower level.
    func parent(of index: Int, column: Int, in block: ClosedRange<Int>) -> Int? {
        var line = index - 1
        while line >= block.lowerBound {
            if self.column(line) < column, ListMarker(text(line)) != nil {
                return line
            }
            line -= 1
        }
        return nil
    }

    /// The last line of the children under `index`: the lines after it indented deeper than `column`.
    func subtreeEnd(after index: Int, column: Int, in block: ClosedRange<Int>) -> Int {
        var end = index
        while end + 1 <= block.upperBound, self.column(end + 1) > column {
            end += 1
        }
        return end
    }

    func editLines(_ block: ClosedRange<Int>) -> [EditLine] {
        block.map { index in
            EditLine(
                text: text(index),
                terminator: ns.substring(with: NSRange(location: lines[index].contentEnd, length: lines[index].end - lines[index].contentEnd))
            )
        }
    }

    /// Where the selection's ends sit, relative to the text after each line's marker.
    func anchors(_ selection: NSRange, in block: ClosedRange<Int>) -> (Anchor, Anchor) {
        func anchor(_ location: Int) -> Anchor {
            let index = min(max(lineIndex(at: location), block.lowerBound), block.upperBound)
            let text = self.text(index)
            let start = Document.contentStart(text)
            return Anchor(line: index - block.lowerBound, offset: location - lines[index].start - start)
        }
        return (anchor(selection.location), anchor(selection.location + selection.length))
    }

    /// The smallest replacement that turns the block's lines into `region`, with the selection at the anchors.
    func edit(replacing block: ClosedRange<Int>, with region: [EditLine], selection: (Anchor, Anchor)) -> MorphComposerListEditing.Edit {
        let regionStart = lines[block.lowerBound].start
        let oldRegion = ns.substring(with: NSRange(location: regionStart, length: lines[block.upperBound].end - regionStart)) as NSString
        let newRegion = region.map { $0.text + $0.terminator }.joined() as NSString

        func position(_ anchor: Anchor) -> Int {
            var offset = 0
            for line in region.prefix(anchor.line) {
                offset += (line.text + line.terminator).utf16.count
            }
            let text = region[anchor.line].text
            let inLine = min(max(0, Document.contentStart(text) + anchor.offset), text.utf16.count)
            return regionStart + offset + inLine
        }
        let start = position(selection.0)
        let end = max(start, position(selection.1))

        var prefix = 0
        let shorter = min(oldRegion.length, newRegion.length)
        while prefix < shorter, oldRegion.character(at: prefix) == newRegion.character(at: prefix) {
            prefix += 1
        }
        var suffix = 0
        while suffix < shorter - prefix,
              oldRegion.character(at: oldRegion.length - 1 - suffix) == newRegion.character(at: newRegion.length - 1 - suffix) {
            suffix += 1
        }
        let range = NSRange(location: regionStart + prefix, length: oldRegion.length - prefix - suffix)
        let replacement = newRegion.substring(with: NSRange(location: prefix, length: newRegion.length - prefix - suffix))
        return MorphComposerListEditing.Edit(
            range: range,
            replacement: replacement,
            selection: NSRange(location: start, length: end - start)
        )
    }

    /// Where a line's text starts: after its list marker, or after its indent.
    static func contentStart(_ text: String) -> Int {
        if let marker = ListMarker(text) {
            return marker.contentStart
        }
        return text.prefix { $0 == " " || $0 == "\t" }.utf16.count
    }
}
