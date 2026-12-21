#if os(macOS)
import AppKit
import SwiftUI
import MorphCore

extension NSAttributedString.Key {
    /// On a bullet item's `-`: the item's depth, for `MorphComposerLayoutManager` to draw its circle.
    static let morphComposerBullet = NSAttributedString.Key("MorphComposerBullet")
    /// A list marker the composer styled, so restyling can return it to plain text.
    static let morphComposerListMarker = NSAttributedString.Key("MorphComposerListMarker")
}

/// Draws the Markdown lists in a composer field as lists: `-` as a circle, `1.` in a medium weight, each level
/// indented and wrapped lines hanging under the item's text, with the same columns as a list in a conversation.
/// Only attributes and glyphs change, so the text stays Markdown and copying or sending keeps `- ` and `1. `.
/// It is the text storage's delegate, restyling the lists an edit touches before they are laid out;
/// `MorphComposerLayoutManager` draws the circles.
final class MorphComposerListStyler: NSObject, NSTextStorageDelegate {
    /// How far each level of nesting moves an item.
    static let levelIndent: CGFloat = 18

    private static let markerColor = NSColor(AnymorphColor.fgSecondary)
    private static let nestedMarkerColor = NSColor(AnymorphColor.fgTertiary)

    private struct FontCacheKey: Hashable {
        let fontName: String
        let pointSize: CGFloat
    }

    private final class FontMetricsCache {
        let spaceWidth: CGFloat
        let dashWidth: CGFloat
        let asteriskWidth: CGFloat
        let plusWidth: CGFloat
        let numberFont: NSFont
        private var numberWidths: [String: CGFloat] = [:]
        private var taskWidths: [String: CGFloat] = [:]

        init(font: NSFont) {
            self.spaceWidth = Self.measure(" ", font: font)
            self.dashWidth = Self.measure("-", font: font)
            self.asteriskWidth = Self.measure("*", font: font)
            self.plusWidth = Self.measure("+", font: font)
            self.numberFont = NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .medium)
        }

        func bulletWidth(in text: NSString, range: NSRange, font: NSFont) -> CGFloat {
            if range.length == 1 {
                switch text.character(at: range.location) {
                case 0x2D: return dashWidth
                case 0x2A: return asteriskWidth
                case 0x2B: return plusWidth
                default: break
                }
            }
            return Self.measure(text.substring(with: range), font: font)
        }

        func numberWidth(for marker: String) -> CGFloat {
            if let cached = numberWidths[marker] {
                return cached
            }
            let width = Self.measure(marker, font: numberFont)
            if numberWidths.count < 256 {
                numberWidths[marker] = width
            }
            return width
        }

        func taskWidth(for task: String, font: NSFont) -> CGFloat {
            if let cached = taskWidths[task] {
                return cached
            }
            let width = Self.measure(task, font: font)
            if taskWidths.count < 32 {
                taskWidths[task] = width
            }
            return width
        }

        private static func measure(_ string: String, font: NSFont) -> CGFloat {
            (string as NSString).size(withAttributes: [.font: font]).width
        }
    }

    var font: NSFont
    var color: NSColor
    /// Set when an edit adds or removes a code fence line, which changes how every line below reads.
    var fenceMayHaveChanged = false

    private var metricsCache: [FontCacheKey: FontMetricsCache] = [:]
    private var lastMetricsKey: FontCacheKey?
    private var lastMetrics: FontMetricsCache?

    init(font: NSFont, color: NSColor) {
        self.font = font
        self.color = color
    }

    private func metrics(for font: NSFont) -> FontMetricsCache {
        let key = FontCacheKey(fontName: font.fontName, pointSize: font.pointSize)
        if lastMetricsKey == key, let lastMetrics {
            return lastMetrics
        }
        if let existing = metricsCache[key] {
            lastMetricsKey = key
            lastMetrics = existing
            return existing
        }
        if metricsCache.count >= 16 {
            metricsCache.removeAll(keepingCapacity: true)
        }
        let created = FontMetricsCache(font: font)
        metricsCache[key] = created
        lastMetricsKey = key
        lastMetrics = created
        return created
    }

    // MARK: Text storage

    func textStorage(
        _ textStorage: NSTextStorage,
        didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters) else { return }
        let fenceChanged = fenceMayHaveChanged
        fenceMayHaveChanged = false

        if !fenceChanged {
            let ns = textStorage.string as NSString
            let length = ns.length
            guard length > 0 else { return }
            let location = min(max(editedRange.location, 0), length)
            let clamped = NSRange(location: location, length: min(max(editedRange.length, 0), length - location))
            if tryFastPathPlainNonList(in: textStorage, text: ns, edited: clamped, delta: delta) {
                return
            }
            if tryFastPathListItemBody(in: textStorage, text: ns, edited: clamped, delta: delta) {
                return
            }
        }

        let range = MorphComposerListLayout.restyleRange(
            in: textStorage.string,
            edited: editedRange,
            fenceMayHaveChanged: fenceChanged
        )
        restyle(textStorage, range: range)
    }

    /// Returns the lines in `range` to plain text, then styles the list items among them.
    func restyle(_ storage: NSTextStorage, range: NSRange) {
        let length = storage.length
        let start = min(max(range.location, 0), length)
        let range = NSRange(location: start, length: min(max(range.length, 0), length - start))
        guard range.length > 0 else { return }

        if Self.hasListAttributes(in: storage, range: range) {
            storage.removeAttribute(.paragraphStyle, range: range)
            storage.removeAttribute(.kern, range: range)
            storage.removeAttribute(.morphComposerBullet, range: range)
            var styledMarkers: [NSRange] = []
            storage.enumerateAttribute(.morphComposerListMarker, in: range) { value, run, _ in
                if value != nil {
                    styledMarkers.append(run)
                }
            }
            for run in styledMarkers {
                storage.addAttributes([.font: font, .foregroundColor: color], range: run)
                storage.removeAttribute(.morphComposerListMarker, range: run)
            }
        }

        let text = storage.string
        let items = MorphComposerListLayout.items(in: text, range: range)
        guard !items.isEmpty else { return }
        let ns = text as NSString
        let fontMetrics = metrics(for: font)
        for item in items {
            style(item, in: storage, text: ns, metrics: fontMetrics)
        }
    }

    private func style(
        _ item: MorphComposerListLayout.Item,
        in storage: NSTextStorage,
        text: NSString,
        metrics: FontMetricsCache
    ) {
        // Levels past the fifth stay at the fifth's indent, as in a conversation.
        let depth = CGFloat(min(item.depth, 4))
        let spaceWidth = metrics.spaceWidth
        let markerX: CGFloat
        let markerWidth: CGFloat
        let textStart: CGFloat
        switch item.marker {
        case .bullet:
            // The `-` keeps its place, unseen, centered in its column as in a conversation; the layout manager
            // draws a circle on it.
            let width = metrics.bulletWidth(in: text, range: item.markerRange, font: font)
            let leading = 4 + depth * Self.levelIndent
            let column = max(10, width)
            markerX = leading + (column - width) / 2
            markerWidth = width
            textStart = leading + column + 8
            storage.addAttributes([
                .morphComposerBullet: item.depth,
                .morphComposerListMarker: true,
                .foregroundColor: NSColor.clear,
            ], range: item.markerRange)
        case .number:
            // Medium tabular digits, right-aligned in their column so the periods line up.
            let numberFont = metrics.numberFont
            let width = metrics.numberWidth(for: text.substring(with: item.markerRange))
            let leading = 2 + depth * Self.levelIndent
            let column = max(18, width)
            markerX = leading + column - width
            markerWidth = width
            textStart = leading + column + 7
            storage.addAttributes([
                .font: numberFont,
                .foregroundColor: Self.markerColor,
                .morphComposerListMarker: true,
            ], range: item.markerRange)
        }

        let paragraph = NSMutableParagraphStyle()
        if item.indent.length > 0 {
            // The spaces before a nested marker share the room up to it, so each level sits one step deeper.
            let each = markerX / CGFloat(item.indent.length)
            storage.addAttribute(.kern, value: each - spaceWidth, range: item.indent)
        } else {
            paragraph.firstLineHeadIndent = markerX
        }
        // The space after the marker reaches to where the item's text starts.
        storage.addAttribute(.kern, value: textStart - markerX - markerWidth - spaceWidth, range: item.space)
        var hang = textStart
        if let task = item.task {
            storage.addAttributes([.foregroundColor: Self.markerColor, .morphComposerListMarker: true], range: task)
            hang += metrics.taskWidth(for: text.substring(with: task), font: font)
        }
        // Wrapped lines start under the item's text.
        paragraph.headIndent = hang
        let lineEnd = min(NSMaxRange(item.line) + 1, storage.length)
        storage.addAttribute(
            .paragraphStyle,
            value: paragraph,
            range: NSRange(location: item.line.location, length: lineEnd - item.line.location)
        )
    }

    // MARK: Fast paths

    private static func isTriggerOrIndentChar(_ ch: unichar) -> Bool {
        ch == 0x20
            || ch == 0x09
            || ch == 0x2D
            || ch == 0x2A
            || ch == 0x2B
            || (0x30...0x39).contains(ch)
            || ch == 0x60
            || ch == 0x7E
    }

    private static func isNewlineChar(_ ch: unichar) -> Bool {
        ch == 0x0A || ch == 0x0D || ch == 0x2028 || ch == 0x2029
    }

    private static func lineStartsWithTriggerOrIndent(_ ns: NSString, line: NSRange) -> Bool {
        guard line.length > 0 else { return false }
        let ch = ns.character(at: line.location)
        if isNewlineChar(ch) { return false }
        return isTriggerOrIndentChar(ch)
    }

    private static func hasListAttributes(in storage: NSTextStorage, range: NSRange) -> Bool {
        guard range.length > 0 else { return false }
        var loc = range.location
        let end = NSMaxRange(range)
        var effective = NSRange(location: 0, length: 0)
        while loc < end {
            let attrs = storage.attributes(at: loc, longestEffectiveRange: &effective, in: range)
            if attrs[.paragraphStyle] != nil
                || attrs[.kern] != nil
                || attrs[.morphComposerBullet] != nil
                || attrs[.morphComposerListMarker] != nil {
                return true
            }
            let next = NSMaxRange(effective)
            if next <= loc { break }
            loc = next
        }
        return false
    }

    private func tryFastPathPlainNonList(
        in storage: NSTextStorage,
        text ns: NSString,
        edited: NSRange,
        delta: Int
    ) -> Bool {
        let length = ns.length
        let editedLines = ns.lineRange(for: edited)
        guard editedLines.length > 0 else { return false }

        var lineCount = 0
        var scan = editedLines.location
        let linesEnd = NSMaxRange(editedLines)
        while scan < linesEnd {
            var lineStart = 0
            var lineEnd = 0
            var contentsEnd = 0
            ns.getLineStart(&lineStart, end: &lineEnd, contentsEnd: &contentsEnd, for: NSRange(location: scan, length: 0))
            let content = NSRange(location: lineStart, length: contentsEnd - lineStart)
            if Self.lineStartsWithTriggerOrIndent(ns, line: content) {
                return false
            }
            lineCount += 1
            guard lineEnd > scan else { break }
            scan = lineEnd
        }

        if Self.hasListAttributes(in: storage, range: editedLines) {
            return false
        }

        if lineCount == 1 && delta == edited.length && edited.location > editedLines.location {
            return true
        }

        if editedLines.location > 0 {
            let prev = ns.lineRange(for: NSRange(location: editedLines.location - 1, length: 0))
            if Self.lineStartsWithTriggerOrIndent(ns, line: prev)
                || Self.hasListAttributes(in: storage, range: prev) {
                return false
            }
        }
        if linesEnd < length {
            let next = ns.lineRange(for: NSRange(location: linesEnd, length: 0))
            if Self.lineStartsWithTriggerOrIndent(ns, line: next)
                || Self.hasListAttributes(in: storage, range: next) {
                return false
            }
        }
        return true
    }

    private func tryFastPathListItemBody(
        in storage: NSTextStorage,
        text ns: NSString,
        edited: NSRange,
        delta: Int
    ) -> Bool {
        let length = ns.length
        var lineStart = 0
        var lineEnd = 0
        var contentsEnd = 0
        ns.getLineStart(&lineStart, end: &lineEnd, contentsEnd: &contentsEnd, for: edited)

        let editedEnd = NSMaxRange(edited)
        guard lineStart < contentsEnd, editedEnd <= contentsEnd else { return false }
        if edited.length > 0 {
            for idx in edited.location..<editedEnd {
                if Self.isNewlineChar(ns.character(at: idx)) {
                    return false
                }
            }
        }

        guard let existingPara = storage.attribute(.paragraphStyle, at: lineStart, effectiveRange: nil) as? NSParagraphStyle else {
            return false
        }

        var markerLoc = lineStart
        while markerLoc < contentsEnd && ns.character(at: markerLoc) == 0x20 {
            markerLoc += 1
        }
        guard markerLoc < contentsEnd else { return false }

        var markerEff = NSRange(location: 0, length: 0)
        guard storage.attribute(.morphComposerListMarker, at: markerLoc, effectiveRange: &markerEff) != nil else {
            return false
        }
        let markerEnd = min(NSMaxRange(markerEff), contentsEnd)
        guard markerEff.location == markerLoc, markerEnd > markerLoc else { return false }

        let spaceLoc = markerEnd
        guard spaceLoc < contentsEnd, ns.character(at: spaceLoc) == 0x20 else { return false }
        let afterSpace = spaceLoc + 1

        if afterSpace < contentsEnd {
            var taskEff = NSRange(location: 0, length: 0)
            if storage.attribute(.morphComposerListMarker, at: afterSpace, effectiveRange: &taskEff) != nil {
                let bodyStart = min(NSMaxRange(taskEff), contentsEnd)
                guard edited.location >= bodyStart else { return false }
                let lastTaskChar = ns.character(at: bodyStart - 1)
                if edited.location == bodyStart {
                    guard lastTaskChar == 0x20 || lastTaskChar == 0x09 else { return false }
                }
                if bodyStart < contentsEnd {
                    let firstBodyChar = ns.character(at: bodyStart)
                    if firstBodyChar == 0x20 || firstBodyChar == 0x09 {
                        return false
                    }
                }
            } else {
                guard edited.location >= afterSpace else { return false }
                let firstBodyChar = ns.character(at: afterSpace)
                if firstBodyChar == 0x20 || firstBodyChar == 0x09 || firstBodyChar == 0x5B {
                    return false
                }
            }
        } else {
            guard edited.location >= afterSpace else { return false }
        }

        let deletedLength = edited.length - delta
        if deletedLength > 0 {
            if editedEnd < lineEnd {
                let trailingPara = storage.attribute(.paragraphStyle, at: editedEnd, effectiveRange: nil) as? NSParagraphStyle
                guard trailingPara === existingPara else { return false }
            } else if !(editedEnd == length && deletedLength <= 1) {
                return false
            }
        }

        if edited.length > 0 {
            var loc = edited.location
            var eff = NSRange(location: 0, length: 0)
            var needsParagraph = false
            while loc < editedEnd {
                let attrs = storage.attributes(at: loc, longestEffectiveRange: &eff, in: edited)
                if (attrs[.paragraphStyle] as? NSParagraphStyle) !== existingPara {
                    needsParagraph = true
                }
                if attrs[.kern] != nil || attrs[.morphComposerBullet] != nil || attrs[.morphComposerListMarker] != nil {
                    return false
                }
                let next = NSMaxRange(eff)
                if next <= loc { break }
                loc = next
            }
            if needsParagraph {
                storage.addAttribute(.paragraphStyle, value: existingPara, range: edited)
            }
        }
        return true
    }
}

/// The composer's layout manager: draws a circle on each bullet item's `-`, filled at the top level and hollow one
/// level down, like `•` and `◦` in a conversation but large enough to read as circles.
final class MorphComposerLayoutManager: NSLayoutManager {
    private static let topColor = NSColor(AnymorphColor.fgSecondary)
    private static let nestedColor = NSColor(AnymorphColor.fgTertiary)

    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)
        guard glyphsToShow.length > 0, let storage = textStorage else { return }
        let characters = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        guard NSMaxRange(characters) <= storage.length else { return }
        storage.enumerateAttribute(.morphComposerBullet, in: characters) { value, run, _ in
            guard let depth = value as? Int else { return }
            for index in run.location..<NSMaxRange(run) {
                let glyph = glyphIndexForCharacter(at: index)
                guard NSLocationInRange(glyph, glyphsToShow),
                      let container = textContainer(forGlyphAt: glyph, effectiveRange: nil) else { continue }
                let font = storage.attribute(.font, at: index, effectiveRange: nil) as? NSFont ?? .systemFont(ofSize: 14)
                let line = lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                let box = boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
                let baseline = line.minY + location(forGlyphAt: glyph).y
                let diameter = (font.pointSize * 0.36 * 2).rounded() / 2
                let center = NSPoint(x: origin.x + box.midX, y: origin.y + baseline - font.xHeight * 0.55)
                let circle = NSRect(
                    x: center.x - diameter / 2,
                    y: center.y - diameter / 2,
                    width: diameter,
                    height: diameter
                )
                (depth == 0 ? Self.topColor : Self.nestedColor).set()
                if depth.isMultiple(of: 2) {
                    NSBezierPath(ovalIn: circle).fill()
                } else {
                    let ring = NSBezierPath(ovalIn: circle.insetBy(dx: 0.5, dy: 0.5))
                    ring.lineWidth = 1
                    ring.stroke()
                }
            }
        }
    }
}
#endif
