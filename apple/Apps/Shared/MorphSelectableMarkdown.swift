#if os(macOS)
import AppKit
import SwiftUI
import MorphCore

// MARK: - Selectable Markdown prose on the Mac
//
// SwiftUI selects inside one `Text` at a time, and `MorphMarkdownText` draws one `Text` per paragraph and list item,
// so a drag could only select the block it started in. Here each run of prose blocks (paragraphs, headings, lists,
// tasks, quotes, rules) becomes one read-only `NSTextView`, and a drag selects across all of it. Code blocks, tables
// and images stay the SwiftUI views they were: code keeps its horizontal scroll, and a selection ends at them.
//
// The text view is TextKit 1 on purpose: its line heights are exact, so a message never jumps while it is measured.
// Its layout follows the SwiftUI renderer point for point:
// - SwiftUI's line box (ascent rounded, descent rounded up, the scale's line spacing between lines but not after
//   the last line of a block), applied by `MorphMarkdownLayoutManager` instead of TextKit's own font metrics.
// - The gaps between blocks from `MorphMarkdownLayout.topSpacing`.
// - List markers in the same columns as the `HStack`s: a bullet centered in 10 points, a number right-aligned in 18.
// - Inline code pills, quote bars and rules drawn behind the text, with the same kerning around code as SwiftUI.
// Copying writes plain text with list markers spelled as Markdown, never the inks of the current appearance.

enum MorphSelectableMarkdown {
    /// `defaults write ai.anymorph.morph.mac morph.code.selectableMarkdown -bool NO` (`ai.anymorph.morph.mac.dev` for
    /// Debug builds) brings back one view per block.
    static let defaultsKey = "morph.code.selectableMarkdown"
    static let isEnabled: Bool = UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
}

// MARK: Segments

extension MorphMarkdownText {
    typealias SelectableSegment = MorphMarkdownSelectableSegment

    nonisolated static func selectableSegments(_ blocks: [Block], preserveLineBreaks: Bool) -> [SelectableSegment] {
        MorphMarkdownDocument.selectableSegments(blocks, preserveLineBreaks: preserveLineBreaks)
    }

    nonisolated static func isProse(_ block: Block, preserveLineBreaks: Bool) -> Bool {
        MorphMarkdownDocument.isProse(block, preserveLineBreaks: preserveLineBreaks)
    }
}

// MARK: Attributes

extension NSAttributedString.Key {
    /// `MorphLineMetrics` for the paragraph: the gaps around its lines.
    static let morphLineMetrics = NSAttributedString.Key("ai.anymorph.markdown.lineMetrics")
    /// `MorphFontMetrics` of the font the builder chose for the run. TextKit swaps in fallback fonts (Apple SD Gothic
    /// Neo for Hangul) in `.font`; SwiftUI sizes lines by the chosen font, so this keeps it.
    static let morphFontMetrics = NSAttributedString.Key("ai.anymorph.markdown.fontMetrics")
    /// `MorphInlineCodeChip` on an inline code span that gets a pill.
    static let morphInlineCode = NSAttributedString.Key("ai.anymorph.markdown.inlineCode")
    /// `MorphQuoteMark` on every paragraph inside a quote.
    static let morphQuote = NSAttributedString.Key("ai.anymorph.markdown.quote")
    /// Marks the placeholder character a horizontal rule is drawn over.
    static let morphRule = NSAttributedString.Key("ai.anymorph.markdown.rule")
}

/// A font's line box as SwiftUI measures it: the ascent rounded and the descent rounded up, so a 15-point line is
/// 19 points tall where TextKit would make it 18 (or 15.45 on a line of Hangul alone).
final class MorphFontMetrics: NSObject {
    let ascent: CGFloat
    let descent: CGFloat

    init(ascent: CGFloat, descent: CGFloat) {
        self.ascent = ascent
        self.descent = descent
    }

    convenience init(font: NSFont) {
        self.init(ascent: font.ascender.rounded(), descent: (-font.descender).rounded(.up))
    }
}

/// How a paragraph's lines stack. Each line is as tall as the tallest chosen font on it, as in SwiftUI, so a line
/// holding only inline code is shorter than a line of body text.
final class MorphLineMetrics: NSObject {
    /// For a line with no text of its own; a rule's line always uses it.
    let fallback: MorphFontMetrics
    /// Whether every line uses `fallback` whatever its fonts, as the rule's 5-point line does.
    let isFixed: Bool
    /// Between the lines of one block; the last line of a block gets none.
    let lineSpacing: CGFloat
    /// Above the block's first line.
    let spacingBefore: CGFloat

    init(fallback: MorphFontMetrics, isFixed: Bool = false, lineSpacing: CGFloat, spacingBefore: CGFloat) {
        self.fallback = fallback
        self.isFixed = isFixed
        self.lineSpacing = lineSpacing
        self.spacingBefore = spacingBefore
    }
}

/// One inline code span. Each span is its own object, so two spans side by side stay two pills.
final class MorphInlineCodeChip: NSObject {
    /// How far the pill's right edge stops short of the trailing kern, as in `MorphMarkdownPillBackgroundRenderer`.
    let trailingTrim: CGFloat
    let ascent: CGFloat
    let descent: CGFloat

    init(trailingTrim: CGFloat, font: NSFont) {
        self.trailingTrim = trailingTrim
        self.ascent = font.ascender
        self.descent = -font.descender
    }
}

/// The quotes a paragraph sits in, outermost first. Each quote has its own id so two quotes in a row get two bars.
final class MorphQuoteMark: NSObject {
    let ids: [Int]

    init(ids: [Int]) {
        self.ids = ids
    }
}

/// AppKit inks for the design tokens. `NSColor(Color)` keeps the light and dark variants of `AnymorphColor`, so the
/// text and decorations follow the window's appearance without being built again.
enum MorphMarkdownInk {
    static let primary = NSColor(AnymorphColor.fgPrimary)
    static let secondary = NSColor(AnymorphColor.fgSecondary)
    static let tertiary = NSColor(AnymorphColor.fgTertiary)
    static let link = NSColor(AnymorphColor.fgLink)
    static let code = NSColor(AnymorphColor.fgPrimary.opacity(0.92))
    static let inlineCodeFill = NSColor(AnymorphColor.bgInlineCode)
    static let inlineCodeStroke = NSColor(AnymorphColor.strokeInlineCode)
    static let quoteBar = NSColor(AnymorphColor.strokeBase)
    static let rule = NSColor(AnymorphColor.strokeLight)
    static let findMatchFill = NSColor(AnymorphColor.findMatchFill)
    static let findMatchStroke = NSColor(AnymorphColor.findMatchStroke)
    static let findActiveFill = NSColor(AnymorphColor.bgInverse)
    static let findActiveInk = NSColor(AnymorphColor.fgInverse)
}

// MARK: Content

/// A run of prose blocks as attributed text, shared by every view that shows the same blocks.
@MainActor
final class MorphSelectableMarkdownContent {
    let attributed: NSAttributedString
    let hasLinks: Bool
    let hasQuotes: Bool
    let headingRangesByBlockId: [Int: NSRange]
    /// Sizes measured per container width and screen, so a view made again sizes itself without laying out again.
    var sizes: [SizeKey: CGSize] = [:]
    private var sizeOrder: [SizeKey] = []
    private static let maxCachedSizes = 16

    struct SizeKey: Hashable {
        let width: CGFloat
        let scale: CGFloat
    }

    private init(attributed: NSAttributedString, hasLinks: Bool, hasQuotes: Bool, headingRangesByBlockId: [Int: NSRange]) {
        self.attributed = attributed
        self.hasLinks = hasLinks
        self.hasQuotes = hasQuotes
        self.headingRangesByBlockId = headingRangesByBlockId
    }

    func cachedSize(for key: SizeKey) -> CGSize? {
        guard let size = sizes[key] else { return nil }
        if let idx = sizeOrder.firstIndex(of: key), idx != sizeOrder.count - 1 {
            sizeOrder.remove(at: idx)
            sizeOrder.append(key)
        }
        return size
    }

    func storeSize(_ size: CGSize, for key: SizeKey) {
        if sizes[key] != nil {
            if let idx = sizeOrder.firstIndex(of: key), idx != sizeOrder.count - 1 {
                sizeOrder.remove(at: idx)
                sizeOrder.append(key)
            }
            sizes[key] = size
            return
        }
        while sizeOrder.count >= Self.maxCachedSizes, !sizeOrder.isEmpty {
            let oldest = sizeOrder.removeFirst()
            sizes.removeValue(forKey: oldest)
        }
        sizeOrder.append(key)
        sizes[key] = size
    }

    static func clearCache() {
        segmentCache.removeAll()
        fallbackBlocksCache.removeAll()
    }

    static func trimCache(aggressive: Bool = false) {
        if aggressive {
            segmentCache.removeAll()
            fallbackBlocksCache.removeAll()
        } else {
            segmentCache.trim()
            fallbackBlocksCache.trim()
        }
    }

    private struct SegmentKey: Hashable {
        let documentKey: MorphMarkdownDocumentCacheKey
        let segmentId: Int
        let lazyChunked: Bool
        let scale: AnymorphTypeScale
        let defaultColor: Color
        let preserveLineBreaks: Bool
        let linkFiles: Bool
        let displayScale: CGFloat
    }

    private struct BlocksKey: Hashable {
        let blocks: [MorphMarkdownText.Block]
        let scale: AnymorphTypeScale
        let defaultColor: Color
        let preserveLineBreaks: Bool
        let linkFiles: Bool
        let displayScale: CGFloat
    }

    private static var segmentCache = MorphBoundedCache<SegmentKey, MorphSelectableMarkdownContent>(maxEntries: 512)
    private static var fallbackBlocksCache = MorphBoundedCache<BlocksKey, MorphSelectableMarkdownContent>(maxEntries: 64)

    private static func build(
        blocks: [MorphMarkdownText.Block],
        scale: AnymorphTypeScale,
        defaultColor: Color,
        preserveLineBreaks: Bool,
        linkFiles: Bool,
        displayScale: CGFloat,
        cacheParse: Bool
    ) -> MorphSelectableMarkdownContent {
        var builder = MorphSelectableMarkdownBuilder(
            scale: scale,
            preserveLineBreaks: preserveLineBreaks,
            linkFiles: linkFiles,
            displayScale: displayScale,
            cacheParse: cacheParse
        )
        builder.output.beginEditing()
        builder.appendBlocks(
            blocks,
            firstGap: 0,
            context: .init(defaultColor: NSColor(defaultColor), indent: 0, quoteIds: [])
        )
        builder.output.endEditing()
        var foundLinks = false
        builder.output.enumerateAttribute(.link, in: NSRange(location: 0, length: builder.output.length)) { value, _, stop in
            if value != nil {
                foundLinks = true
                stop.pointee = true
            }
        }
        var hasQuotes = false
        for block in blocks {
            if case .quote = block { hasQuotes = true; break }
        }
        return MorphSelectableMarkdownContent(
            attributed: builder.output,
            hasLinks: foundLinks,
            hasQuotes: hasQuotes,
            headingRangesByBlockId: builder.headingRangesByBlockId
        )
    }

    static func make(
        documentKey: MorphMarkdownDocumentCacheKey,
        segmentId: Int,
        lazyChunked: Bool = false,
        blocks: [MorphMarkdownText.Block],
        scale: AnymorphTypeScale,
        defaultColor: Color,
        preserveLineBreaks: Bool,
        linkFiles: Bool,
        displayScale: CGFloat,
        cache useCache: Bool = true
    ) -> MorphSelectableMarkdownContent {
        guard useCache else {
            return build(
                blocks: blocks,
                scale: scale,
                defaultColor: defaultColor,
                preserveLineBreaks: preserveLineBreaks,
                linkFiles: linkFiles,
                displayScale: displayScale,
                cacheParse: false
            )
        }
        let key = SegmentKey(
            documentKey: documentKey,
            segmentId: segmentId,
            lazyChunked: lazyChunked,
            scale: scale,
            defaultColor: defaultColor,
            preserveLineBreaks: preserveLineBreaks,
            linkFiles: linkFiles,
            displayScale: displayScale
        )
        if let hit = segmentCache.value(forKey: key) {
            return hit
        }
        let content = build(
            blocks: blocks,
            scale: scale,
            defaultColor: defaultColor,
            preserveLineBreaks: preserveLineBreaks,
            linkFiles: linkFiles,
            displayScale: displayScale,
            cacheParse: true
        )
        segmentCache.insert(content, forKey: key)
        return content
    }

    static func make(
        blocks: [MorphMarkdownText.Block],
        scale: AnymorphTypeScale,
        defaultColor: Color,
        preserveLineBreaks: Bool,
        linkFiles: Bool,
        displayScale: CGFloat,
        cache useCache: Bool = true
    ) -> MorphSelectableMarkdownContent {
        guard useCache else {
            return build(
                blocks: blocks,
                scale: scale,
                defaultColor: defaultColor,
                preserveLineBreaks: preserveLineBreaks,
                linkFiles: linkFiles,
                displayScale: displayScale,
                cacheParse: false
            )
        }
        let key = BlocksKey(
            blocks: blocks,
            scale: scale,
            defaultColor: defaultColor,
            preserveLineBreaks: preserveLineBreaks,
            linkFiles: linkFiles,
            displayScale: displayScale
        )
        if let hit = fallbackBlocksCache.value(forKey: key) {
            return hit
        }
        let content = build(
            blocks: blocks,
            scale: scale,
            defaultColor: defaultColor,
            preserveLineBreaks: preserveLineBreaks,
            linkFiles: linkFiles,
            displayScale: displayScale,
            cacheParse: true
        )
        fallbackBlocksCache.insert(content, forKey: key)
        return content
    }
}

// MARK: Builder

/// Turns prose blocks into one attributed string laid out like `MorphMarkdownText`'s SwiftUI blocks.
@MainActor
struct MorphSelectableMarkdownBuilder {
    struct Context {
        var defaultColor: NSColor
        /// Extra leading for everything inside quotes, 12 points per quote.
        var indent: CGFloat
        var quoteIds: [Int]
    }

    let scale: AnymorphTypeScale
    let preserveLineBreaks: Bool
    let linkFiles: Bool
    /// Points per pixel step, for sizing markers the way SwiftUI sizes their `Text`.
    let displayScale: CGFloat
    let cacheParse: Bool
    let output = NSMutableAttributedString()
    var headingRangesByBlockId: [Int: NSRange] = [:]
    private var nextQuoteId = 0
    private var lastParagraphAttributes: [NSAttributedString.Key: Any] = [:]

    private struct MarkerWidthKey: Hashable {
        let text: String
        let font: NSFont
        let displayScaleTenths: Int
    }

    private static var markerWidthCache: [MarkerWidthKey: CGFloat] = [:]
    private static var italicFontCache: [NSFont: NSFont] = [:]
    private static var fontMetricsCache: [NSFont: MorphFontMetrics] = [:]

    private static let openingBrackets: Set<Character> = ["(", "[", "{", "“", "‘"]
    private static let closingPunctuation: Set<Character> = [")", "]", "}", ",", ".", ":", ";", "!", "?", "”", "’"]

    init(scale: AnymorphTypeScale, preserveLineBreaks: Bool, linkFiles: Bool, displayScale: CGFloat, cacheParse: Bool = true) {
        self.scale = scale
        self.preserveLineBreaks = preserveLineBreaks
        self.linkFiles = linkFiles
        self.displayScale = max(1, displayScale)
        self.cacheParse = cacheParse
    }

    mutating func appendBlocks(_ blocks: [MorphMarkdownText.Block], firstGap: CGFloat, context: Context) {
        for (index, block) in blocks.enumerated() {
            let gap = index == 0
                ? firstGap
                : CGFloat(MorphMarkdownLayout.topSpacing(previous: blocks[index - 1].layoutKind, current: block.layoutKind))
            append(block, gap: gap, context: context)
        }
    }

    private mutating func append(_ block: MorphMarkdownText.Block, gap: CGFloat, context: Context) {
        switch block {
        case .heading(let blockId, let level, let text):
            let headingScale = MorphMarkdownText.headingScale(for: level, baseScale: scale)
            let color = level >= 6 ? MorphMarkdownInk.secondary : MorphMarkdownInk.primary
            let body = inline(text, scale: headingScale, weight: .semibold, color: color)
            body.addAttribute(.morphHeadingLevel, value: level, range: NSRange(location: 0, length: body.length))
            let start = output.length > 0 ? output.length + 1 : 0
            if context.quoteIds.isEmpty, body.length > 0 {
                headingRangesByBlockId[blockId] = NSRange(location: start, length: body.length)
            }
            appendParagraph(
                body,
                style: Self.paragraphStyle(firstLine: context.indent, head: context.indent),
                metrics: MorphLineMetrics(
                    fallback: MorphFontMetrics(font: Self.font(headingScale, weight: .semibold)),
                    lineSpacing: headingScale.lineSpacing,
                    spacingBefore: gap
                ),
                context: context
            )

        case .paragraph(_, let text):
            let isLead = MorphMarkdownLayout.isStandaloneEmphasisParagraph(text)
            let body = inline(text, scale: scale, weight: .regular, color: isLead ? MorphMarkdownInk.primary : context.defaultColor)
            appendParagraph(
                body,
                style: Self.paragraphStyle(firstLine: context.indent, head: context.indent),
                metrics: bodyMetrics(gap),
                context: context
            )

        case .bullet(_, let depth, let text):
            let marker = depth == 0 ? "•" : (depth == 1 ? "◦" : "–")
            let markerColor = depth == 0 ? MorphMarkdownInk.secondary : MorphMarkdownInk.tertiary
            let markerFont = Self.font(scale, weight: .regular)
            let markerWidth = width(marker, font: markerFont)
            let leading = context.indent + CGFloat(4 + min(depth, 4) * 18)
            let column = max(10, markerWidth)
            let textStart = leading + column + 8
            let item = NSMutableAttributedString(
                string: marker + "\t",
                attributes: [
                    .font: markerFont,
                    .foregroundColor: markerColor,
                    .morphCopyText: Self.listIndent(depth) + "- ",
                ]
            )
            item.append(inline(text, scale: scale, weight: .regular, color: context.defaultColor))
            appendParagraph(
                item,
                style: Self.paragraphStyle(
                    // SwiftUI centers the marker in its column and snaps the marker's frame to the pixel grid.
                    firstLine: leading + ((column - markerWidth) / 2 * displayScale).rounded() / displayScale,
                    head: textStart,
                    tab: textStart
                ),
                metrics: bodyMetrics(gap),
                context: context
            )

        case .task(_, let depth, let checked, let text):
            let leading = context.indent + CGFloat(4 + min(depth, 4) * 18)
            let textStart = leading + MorphCheckboxAttachmentCell.size.width + 8
            let attachment = NSTextAttachment()
            attachment.attachmentCell = MorphCheckboxAttachmentCell(checked: checked)
            let item = NSMutableAttributedString(attachment: attachment)
            item.append(NSAttributedString(string: "\t"))
            item.addAttributes(
                [
                    .font: Self.font(scale, weight: .regular),
                    .morphCopyText: Self.listIndent(depth) + (checked ? "- [x] " : "- [ ] "),
                ],
                range: NSRange(location: 0, length: item.length)
            )
            let color = checked ? MorphMarkdownInk.secondary : context.defaultColor
            item.append(inline(text, scale: scale, weight: .regular, color: color))
            appendParagraph(
                item,
                style: Self.paragraphStyle(firstLine: leading, head: textStart, tab: textStart),
                metrics: bodyMetrics(gap),
                context: context
            )

        case .numbered(_, let depth, let marker, let text):
            let markerFont = NSFont.monospacedDigitSystemFont(ofSize: scale.size, weight: .regular)
            let markerWidth = width(marker, font: markerFont)
            let leading = context.indent + CGFloat(2 + min(depth, 4) * 18)
            let column = max(18, markerWidth)
            let textStart = leading + column + 7
            let item = NSMutableAttributedString(
                string: marker + "\t",
                attributes: [
                    .font: markerFont,
                    .foregroundColor: MorphMarkdownInk.secondary,
                    .morphCopyText: Self.listIndent(depth) + marker + " ",
                ]
            )
            item.append(inline(text, scale: scale, weight: .regular, color: context.defaultColor))
            appendParagraph(
                item,
                style: Self.paragraphStyle(firstLine: leading + column - markerWidth, head: textStart, tab: textStart),
                metrics: bodyMetrics(gap),
                context: context
            )

        case .quote(_, let text):
            nextQuoteId += 1
            var inner = context
            inner.indent += 12
            inner.quoteIds.append(nextQuoteId)
            inner.defaultColor = MorphMarkdownInk.secondary
            let nested = MorphMarkdownText.cachedBlocks(
                for: text,
                skipDuplicateTitle: nil,
                preserveLineBreaks: preserveLineBreaks,
                cache: cacheParse
            )
            appendBlocks(nested, firstGap: gap, context: inner)

        case .rule:
            // A zero-width placeholder on a 5-point line, the height of `AnymorphDivider().padding(.vertical, 2)`.
            let rule = NSMutableAttributedString(
                string: "\u{200B}",
                attributes: [
                    .font: Self.font(scale, weight: .regular),
                    .morphRule: true,
                    .morphCopyText: "---",
                ]
            )
            appendParagraph(
                rule,
                style: Self.paragraphStyle(firstLine: context.indent, head: context.indent),
                metrics: MorphLineMetrics(
                    fallback: MorphFontMetrics(ascent: 5, descent: 0),
                    isFixed: true,
                    lineSpacing: 0,
                    spacingBefore: gap
                ),
                context: context
            )

        case .code, .images, .table, .math:
            // `MorphMarkdownText.isProse` keeps these out of text runs; they stay SwiftUI views.
            break
        }
    }

    private func bodyMetrics(_ gap: CGFloat) -> MorphLineMetrics {
        MorphLineMetrics(
            fallback: MorphFontMetrics(font: Self.font(scale, weight: .regular)),
            lineSpacing: scale.lineSpacing,
            spacingBefore: gap
        )
    }

    private mutating func appendParagraph(
        _ body: NSMutableAttributedString,
        style: NSParagraphStyle,
        metrics: MorphLineMetrics,
        context: Context
    ) {
        if output.length > 0 {
            output.append(NSAttributedString(string: "\n", attributes: lastParagraphAttributes))
        }
        // Record each run's chosen font before TextKit can swap in fallbacks.
        let whole = NSRange(location: 0, length: body.length)
        body.enumerateAttribute(.font, in: whole) { value, range, _ in
            guard let font = value as? NSFont else { return }
            body.addAttribute(.morphFontMetrics, value: fontMetrics(font), range: range)
        }
        var attributes: [NSAttributedString.Key: Any] = [
            .paragraphStyle: style,
            .morphLineMetrics: metrics,
        ]
        if !context.quoteIds.isEmpty {
            attributes[.morphQuote] = MorphQuoteMark(ids: context.quoteIds)
            attributes[.morphQuoteDepth] = context.quoteIds.count
        }
        body.addAttributes(attributes, range: whole)
        output.append(body)
        let separatorFont = Self.font(scale, weight: .regular)
        attributes[.font] = separatorFont
        attributes[.morphFontMetrics] = fontMetrics(separatorFont)
        lastParagraphAttributes = attributes
    }

    /// One metrics object per font, so runs in the same font share it across builders.
    private mutating func fontMetrics(_ font: NSFont) -> MorphFontMetrics {
        if let known = Self.fontMetricsCache[font] {
            return known
        }
        if Self.fontMetricsCache.count >= 64 {
            Self.fontMetricsCache.removeAll(keepingCapacity: true)
        }
        let metrics = MorphFontMetrics(font: font)
        Self.fontMetricsCache[font] = metrics
        return metrics
    }

    // MARK: Inline

    /// The same inline styling as `MorphMarkdownText.RenderCache.inlineRendered`, in AppKit attributes.
    private func inline(_ raw: String, scale: AnymorphTypeScale, weight: NSFont.Weight, color: NSColor) -> NSMutableAttributedString {
        let baseFont = Self.font(scale, weight: weight)
        let base: [NSAttributedString.Key: Any] = [.font: baseFont, .foregroundColor: color]
        guard MorphMarkdownText.containsInlineMarkdownSyntax(raw),
              let parsed = MorphMarkdownLayout.parseInlineAttributedString(raw) else {
            let plain = NSMutableAttributedString(string: raw, attributes: base)
            Self.separateLines(plain)
            return plain
        }

        let codeSize = max((scale.size * 0.86).rounded(), 11.5)
        let out = NSMutableAttributedString()
        out.beginEditing()
        var pillRanges: [NSRange] = []

        for run in parsed.runs {
            let text = String(parsed[run.range].characters)
            let intent = run.inlinePresentationIntent
            let isCode = intent?.contains(.code) == true
            let isBold = intent?.contains(.stronglyEmphasized) == true
            let isItalic = intent?.contains(.emphasized) == true
            var attributes = base
            var link = run.link

            if isCode {
                var isFileRef = false
                if linkFiles, link == nil,
                   let reference = MorphFileLink.reference(text),
                   let url = MorphFileLink.url(path: reference.path, line: reference.line) {
                    link = url
                    isFileRef = true
                } else if let existing = link, MorphFileLink.location(from: existing) != nil {
                    isFileRef = true
                }
                attributes[.font] = NSFont.monospacedSystemFont(ofSize: codeSize, weight: isBold ? .semibold : .regular)
                if isFileRef {
                    attributes[.foregroundColor] = MorphMarkdownInk.link
                } else {
                    attributes[.foregroundColor] = isBold ? MorphMarkdownInk.primary : MorphMarkdownInk.code
                    pillRanges.append(NSRange(location: out.length, length: (text as NSString).length))
                }
            } else {
                if isBold {
                    // Strong emphasis stays at the heading weight (600) so bold body text never outweighs a heading.
                    let bold = Self.font(scale, weight: .semibold)
                    attributes[.font] = isItalic ? Self.italic(bold) : bold
                    attributes[.foregroundColor] = MorphMarkdownInk.primary
                } else if isItalic {
                    attributes[.font] = Self.italic(Self.font(scale, weight: .regular))
                }
                if let link {
                    attributes[.foregroundColor] = MorphMarkdownInk.link
                    if MorphFileLink.location(from: link) == nil {
                        attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                    }
                }
            }
            if intent?.contains(.strikethrough) == true {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let link {
                attributes[.link] = link
            }
            var markdown = ""
            if isCode { markdown += "c" }
            if isBold { markdown += "b" }
            if isItalic { markdown += "i" }
            if intent?.contains(.strikethrough) == true { markdown += "s" }
            if !markdown.isEmpty {
                attributes[.morphInlineMarkdown] = markdown
            }
            out.append(NSAttributedString(string: text, attributes: attributes))
        }

        // Breathing room around each pill through kerning, so copied text never gains spaces.
        let string = out.string as NSString
        for range in pillRanges where range.length > 0 {
            if range.location > 0 {
                let previousRange = string.rangeOfComposedCharacterSequence(at: range.location - 1)
                let previous = string.substring(with: previousRange).first ?? " "
                let kern: CGFloat
                if previous.isWhitespace {
                    kern = 1.5
                } else if Self.openingBrackets.contains(previous) {
                    kern = 2.5
                } else {
                    kern = 3.5
                }
                out.addAttribute(.kern, value: kern, range: previousRange)
            }
            let lastRange = string.rangeOfComposedCharacterSequence(at: NSMaxRange(range) - 1)
            let trailingKern: CGFloat
            let trailingTrim: CGFloat
            if NSMaxRange(range) < string.length {
                let nextRange = string.rangeOfComposedCharacterSequence(at: NSMaxRange(range))
                let next = string.substring(with: nextRange).first ?? " "
                if next.isWhitespace {
                    (trailingKern, trailingTrim) = (2.5, 0)
                } else if Self.closingPunctuation.contains(next) {
                    (trailingKern, trailingTrim) = (3.0, 0.5)
                } else {
                    (trailingKern, trailingTrim) = (3.5, 1.0)
                }
            } else {
                (trailingKern, trailingTrim) = (2.5, 0)
            }
            out.addAttribute(.kern, value: trailingKern, range: lastRange)
            let codeFont = out.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
                ?? NSFont.monospacedSystemFont(ofSize: codeSize, weight: .regular)
            out.addAttribute(.morphInlineCode, value: MorphInlineCodeChip(trailingTrim: trailingTrim, font: codeFont), range: range)
        }

        Self.separateLines(out)
        out.endEditing()
        return out
    }

    // MARK: Helpers

    /// A line break inside a block becomes a line separator, so the block stays one paragraph with one gap above it.
    private static func separateLines(_ string: NSMutableAttributedString) {
        string.mutableString.replaceOccurrences(
            of: "\n",
            with: "\u{2028}",
            options: [],
            range: NSRange(location: 0, length: string.length)
        )
    }

    static func font(_ scale: AnymorphTypeScale, weight: NSFont.Weight) -> NSFont {
        NSFont.systemFont(ofSize: scale.size, weight: weight)
    }

    private static func italic(_ font: NSFont) -> NSFont {
        if let cached = italicFontCache[font] {
            return cached
        }
        if italicFontCache.count >= 64 {
            italicFontCache.removeAll(keepingCapacity: true)
        }
        let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.italic))
        let resolved = NSFont(descriptor: descriptor, size: font.pointSize) ?? font
        italicFontCache[font] = resolved
        return resolved
    }

    /// A marker's width as SwiftUI sizes its `Text`: rounded up to the pixel grid, which decides where the item's
    /// text starts once the marker outgrows its column (`10.` and on).
    private func width(_ text: String, font: NSFont) -> CGFloat {
        let key = MarkerWidthKey(
            text: text,
            font: font,
            displayScaleTenths: Int((displayScale * 10).rounded())
        )
        if let cached = Self.markerWidthCache[key] {
            return cached
        }
        if Self.markerWidthCache.count >= 256 {
            Self.markerWidthCache.removeAll(keepingCapacity: true)
        }
        let rawWidth = NSAttributedString(string: text, attributes: [.font: font]).size().width
        let snapped = (rawWidth * displayScale).rounded(.up) / displayScale
        Self.markerWidthCache[key] = snapped
        return snapped
    }

    private static func listIndent(_ depth: Int) -> String {
        String(repeating: "  ", count: min(depth, 4))
    }

    private static func paragraphStyle(firstLine: CGFloat, head: CGFloat, tab: CGFloat? = nil) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.firstLineHeadIndent = firstLine
        style.headIndent = head
        if let tab {
            style.tabStops = [NSTextTab(textAlignment: .left, location: tab)]
            style.defaultTabInterval = 28
        }
        style.lineBreakMode = .byWordWrapping
        style.lineBreakStrategy = .standard
        return style
    }
}

// MARK: Layout manager

/// Lays out lines in SwiftUI's line boxes and draws inline code pills, quote bars and rules behind the glyphs.
final class MorphMarkdownLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    private static let pillHorizontalPadding: CGFloat = 3.5
    private static let pillVerticalPadding: CGFloat = 1.5
    private static let pillRadius: CGFloat = 4.5
    private static let findHorizontalPadding: CGFloat = 1.5
    private static let findVerticalPadding: CGFloat = 1.0
    private static let findRadius: CGFloat = 3.5

    /// Active and inactive in-thread Find highlight ranges in UTF-16 character coordinates.
    var findHighlights: [CodeFindRange] = []

    /// Fast-path flag mirrored from `MorphSelectableMarkdownContent.hasQuotes` to skip full-storage quote scans.
    var hasQuotes: Bool = true

    /// Cached quote bar vertical extents keyed by container width so repeated tile draws skip full-document scans.
    private var cachedQuoteBars: [(level: Int, rect: CGRect)]?
    private var cachedQuoteBarWidth: CGFloat = -1

    /// Monotonic paragraph cache across sequential wrapped line fragments in `shouldSetLineFragmentRect`.
    private var lastParagraphRange = NSRange(location: NSNotFound, length: 0)
    private var lastParagraphTopY: CGFloat = .nan
    /// Active container origin during `drawBackground(forGlyphRange:at:)` so `fillBackgroundRectArray` can
    /// replace AppKit's 1pt window-integralized selection rects with backing-pixel-aligned geometry.
    private var activeBackgroundDrawOrigin: NSPoint?

    /// Pixels per point of the screen the text is on. SwiftUI rounds each block's height up to whole pixels, and the
    /// blocks below move with it, so the line boxes do the same.
    var pixelScale: CGFloat = 2 {
        didSet {
            guard pixelScale != oldValue, let storage = textStorage else { return }
            cachedQuoteBars = nil
            lastParagraphRange = NSRange(location: NSNotFound, length: 0)
            lastParagraphTopY = .nan
            invalidateLayout(forCharacterRange: NSRange(location: 0, length: storage.length), actualCharacterRange: nil)
        }
    }

    override func invalidateLayout(forCharacterRange charRange: NSRange, actualCharacterRange actualCharRange: NSRangePointer?) {
        cachedQuoteBars = nil
        lastParagraphRange = NSRange(location: NSNotFound, length: 0)
        lastParagraphTopY = .nan
        super.invalidateLayout(forCharacterRange: charRange, actualCharacterRange: actualCharRange)
    }

    override func processEditing(
        for textStorage: NSTextStorage,
        edited editMask: NSTextStorageEditActions,
        range newCharRange: NSRange,
        changeInLength delta: Int,
        invalidatedRange invalidatedCharRange: NSRange
    ) {
        cachedQuoteBars = nil
        lastParagraphRange = NSRange(location: NSNotFound, length: 0)
        lastParagraphTopY = .nan
        super.processEditing(
            for: textStorage,
            edited: editMask,
            range: newCharRange,
            changeInLength: delta,
            invalidatedRange: invalidatedCharRange
        )
    }

    override init() {
        super.init()
        delegate = self
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        delegate = self
    }

    // MARK: Line boxes

    func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
        lineFragmentUsedRect: UnsafeMutablePointer<NSRect>,
        baselineOffset: UnsafeMutablePointer<CGFloat>,
        in textContainer: NSTextContainer,
        forGlyphRange glyphRange: NSRange
    ) -> Bool {
        guard let storage = textStorage else { return false }
        let characters = characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        guard characters.location < storage.length,
              let metrics = storage.attribute(.morphLineMetrics, at: characters.location, effectiveRange: nil) as? MorphLineMetrics
        else { return false }

        let paragraph: NSRange
        if lastParagraphRange.location != NSNotFound,
           characters.location >= lastParagraphRange.location,
           characters.location < NSMaxRange(lastParagraphRange),
           NSMaxRange(lastParagraphRange) <= storage.length {
            paragraph = lastParagraphRange
        } else {
            paragraph = storage.mutableString.paragraphRange(for: NSRange(location: characters.location, length: 0))
            lastParagraphRange = paragraph
            lastParagraphTopY = .nan
        }
        let isFirstLine = characters.location == paragraph.location
        let isLastLine = NSMaxRange(characters) >= NSMaxRange(paragraph)
        let line: (ascent: CGFloat, descent: CGFloat) = metrics.isFixed
            ? (metrics.fallback.ascent, metrics.fallback.descent)
            : Self.lineBox(in: characters, of: storage, fallback: metrics.fallback)
        let before = isFirstLine ? metrics.spacingBefore : 0
        let top = lineFragmentRect.pointee.minY + before
        if isFirstLine {
            lastParagraphTopY = top
        }
        var content = line.ascent + line.descent
        if isLastLine {
            // The block ends on the pixel grid, as SwiftUI's `Text` frame does.
            let blockTop: CGFloat
            if isFirstLine {
                blockTop = top
            } else if !lastParagraphTopY.isNaN {
                blockTop = lastParagraphTopY
            } else {
                blockTop = self.blockTop(paragraph) ?? top
            }
            let height = top + content - blockTop
            content += (height * pixelScale - 0.001).rounded(.up) / pixelScale - height
        }
        let after = isLastLine ? 0 : metrics.lineSpacing

        lineFragmentRect.pointee.size.height = before + content + after
        // The used rect is the line's box without the gaps, so quote bars and the view's height leave them out.
        lineFragmentUsedRect.pointee.origin.y = top
        lineFragmentUsedRect.pointee.size.height = content
        baselineOffset.pointee = before + line.ascent
        return true
    }

    /// Where a block's first line starts. Layout runs top to bottom, so that line is already laid out.
    private func blockTop(_ paragraph: NSRange) -> CGFloat? {
        let glyph = glyphIndexForCharacter(at: paragraph.location)
        guard glyph < numberOfGlyphs else { return nil }
        return lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil, withoutAdditionalLayout: true).minY
    }

    /// The tallest chosen font on a line, leaving out the line and paragraph breaks that end it.
    private static func lineBox(
        in characters: NSRange,
        of storage: NSTextStorage,
        fallback: MorphFontMetrics
    ) -> (ascent: CGFloat, descent: CGFloat) {
        let charEnd = NSMaxRange(characters)
        guard characters.length > 0, charEnd <= storage.length else {
            return (fallback.ascent, fallback.descent)
        }
        let text = storage.mutableString
        var runRange = NSRange(location: 0, length: 0)
        if let firstMetrics = storage.attribute(.morphFontMetrics, at: characters.location, effectiveRange: &runRange) as? MorphFontMetrics,
           NSMaxRange(runRange) >= charEnd {
            for index in characters.location..<charEnd {
                let unit = text.character(at: index)
                if unit != 0x0A && unit != 0x2028 && unit != 0x2029 {
                    return (firstMetrics.ascent, firstMetrics.descent)
                }
            }
            return (fallback.ascent, fallback.descent)
        }
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var found = false
        var cursor = characters.location
        while cursor < charEnd {
            var range = NSRange(location: 0, length: 0)
            let value = storage.attribute(.morphFontMetrics, at: cursor, longestEffectiveRange: &range, in: characters)
            let runEnd = min(charEnd, NSMaxRange(range))
            if let metrics = value as? MorphFontMetrics {
                var hasText = false
                for index in cursor..<runEnd {
                    let unit = text.character(at: index)
                    if unit != 0x0A && unit != 0x2028 && unit != 0x2029 {
                        hasText = true
                        break
                    }
                }
                if hasText {
                    ascent = max(ascent, metrics.ascent)
                    descent = max(descent, metrics.descent)
                    found = true
                }
            }
            cursor = max(cursor + 1, runEnd)
        }
        return found ? (ascent, descent) : (fallback.ascent, fallback.descent)
    }

    // MARK: Decorations

    func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldUseTemporaryAttributes attrs: [NSAttributedString.Key: Any] = [:],
        forDrawingToScreen toScreen: Bool,
        atCharacterIndex charIndex: Int,
        effectiveRange effectiveCharRange: NSRangePointer?
    ) -> [NSAttributedString.Key: Any]? {
        let resolution = MacMarkdownLinkRenderingPolicy.resolveTemporaryAttributes(
            proposed: attrs,
            drawingToScreen: toScreen,
            hasAttachedTextView: textContainers.first?.textView != nil,
            hasLinkAtCharacter: textStorage.map {
                charIndex < $0.length && $0.attribute(.link, at: charIndex, effectiveRange: nil) != nil
            } ?? false,
            proposedRange: effectiveCharRange?.pointee,
            explicitTemporaryAttributes: {
                var tempRange = NSRange(location: charIndex, length: 0)
                let explicit = self.temporaryAttributes(atCharacterIndex: charIndex, effectiveRange: &tempRange)
                return (explicit, tempRange)
            }
        )
        if let effectiveCharRange, let updatedRange = resolution.effectiveRange {
            effectiveCharRange.pointee = updatedRange
        }
        return resolution.attributes
    }

    /// Draws underlines where SwiftUI does. SwiftUI draws one underline per link on a line, placed by the font that
    /// sits lowest across the whole link (the system font when a Hangul link holds a space, the Hangul fallback when
    /// it holds Hangul alone), while TextKit draws one per font run, so Hangul words sat higher than the spaces
    /// between them. The offset is rounded to the pixel grid and the thickness rounded up, never closer to the
    /// baseline than it is thick.
    override func drawUnderline(
        forGlyphRange glyphRange: NSRange,
        underlineType underlineVal: NSUnderlineStyle,
        baselineOffset: CGFloat,
        lineFragmentRect lineRect: NSRect,
        lineFragmentGlyphRange lineGlyphRange: NSRange,
        containerOrigin: NSPoint
    ) {
        let character = characterIndexForGlyph(at: glyphRange.location)
        guard underlineVal == .single,
              let storage = textStorage, character < storage.length,
              let container = textContainer(forGlyphAt: glyphRange.location, effectiveRange: nil),
              let metrics = underlineMetrics(at: character, lineGlyphRange: lineGlyphRange, in: storage)
        else {
            super.drawUnderline(
                forGlyphRange: glyphRange,
                underlineType: underlineVal,
                baselineOffset: baselineOffset,
                lineFragmentRect: lineRect,
                lineFragmentGlyphRange: lineGlyphRange,
                containerOrigin: containerOrigin
            )
            return
        }
        let ink = storage.attribute(.underlineColor, at: character, effectiveRange: nil) as? NSColor
            ?? storage.attribute(.foregroundColor, at: character, effectiveRange: nil) as? NSColor
            ?? .textColor
        let baseline = lineRect.minY + location(forGlyphAt: glyphRange.location).y
        let thickness = max(1, (metrics.thickness * pixelScale).rounded(.up)) / pixelScale
        let offset = max((metrics.offset * pixelScale).rounded() / pixelScale, thickness)
        let bounds = boundingRect(forGlyphRange: glyphRange, in: container)
        ink.setFill()
        NSRect(
            x: containerOrigin.x + bounds.minX,
            y: containerOrigin.y + baseline + offset,
            width: bounds.width,
            height: thickness
        ).fill()
    }

    /// The underline's top below the baseline and its thickness, from the fonts across the whole underlined run on
    /// this line.
    private func underlineMetrics(
        at character: Int,
        lineGlyphRange: NSRange,
        in storage: NSTextStorage
    ) -> (offset: CGFloat, thickness: CGFloat)? {
        let lineCharacters = characterRange(forGlyphRange: lineGlyphRange, actualGlyphRange: nil)
        var run = NSRange()
        guard storage.attribute(.underlineStyle, at: character, longestEffectiveRange: &run, in: lineCharacters) != nil
        else { return nil }
        var position: CGFloat?
        var thickness: CGFloat = 0
        storage.enumerateAttribute(.font, in: run) { value, _, _ in
            guard let font = value as? NSFont else { return }
            position = min(position ?? font.underlinePosition, font.underlinePosition)
            thickness = max(thickness, font.underlineThickness)
        }
        guard let position else { return nil }
        return (-position - thickness / 2, thickness)
    }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        if let storage = textStorage, storage.length > 0, let context = NSGraphicsContext.current?.cgContext {
            let visible = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
            drawQuoteBars(storage: storage, origin: origin, in: context)
            drawRules(storage: storage, visible: visible, origin: origin, in: context)
            drawPills(storage: storage, visible: visible, origin: origin, in: context)
            if !findHighlights.isEmpty {
                drawFindHighlights(storage: storage, visible: visible, origin: origin, in: context)
            }
        }
        let previousOrigin = activeBackgroundDrawOrigin
        activeBackgroundDrawOrigin = origin
        defer { activeBackgroundDrawOrigin = previousOrigin }
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }

    override func fillBackgroundRectArray(
        _ rectArray: UnsafePointer<NSRect>,
        count rectCount: Int,
        forCharacterRange charRange: NSRange,
        color: NSColor
    ) {
        guard rectCount > 0,
              charRange.location != NSNotFound,
              charRange.length > 0,
              Thread.isMainThread,
              NSGraphicsContext.current?.isDrawingToScreen == true,
              let origin = activeBackgroundDrawOrigin,
              let container = textContainers.first,
              let textView = container.textView,
              let storage = textStorage,
              NSMaxRange(charRange) <= storage.length,
              storage.attribute(.backgroundColor, at: charRange.location, effectiveRange: nil) == nil,
              temporaryAttribute(.backgroundColor, atCharacterIndex: charRange.location, effectiveRange: nil) == nil
        else {
            super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: color)
            return
        }

        let fallbackScale = pixelScale
        let (selectedRanges, backingScale): ([NSRange], CGFloat) = MainActor.assumeIsolated {
            (
                textView.selectedRanges.map(\.rangeValue),
                textView.window?.backingScaleFactor ?? fallbackScale
            )
        }
        guard let matchingSelection = MacMarkdownSelectionRenderingPolicy.matchingSelectionRange(
            for: charRange,
            in: selectedRanges
        ) else {
            super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: color)
            return
        }

        var rawCount = 0
        guard let rawPointer = self.rectArray(
            forCharacterRange: charRange,
            withinSelectedCharacterRange: matchingSelection,
            in: container,
            rectCount: &rawCount
        ), rawCount > 0 else {
            return
        }

        let rawRects = (0..<rawCount).map { rawPointer[$0] }
        let aligned = MacMarkdownSelectionRenderingPolicy.pixelAlignedSelectionRects(
            rawRects,
            origin: origin,
            pixelScale: max(1, backingScale)
        )
        guard !aligned.isEmpty else { return }
        aligned.withUnsafeBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            super.fillBackgroundRectArray(
                baseAddress,
                count: buffer.count,
                forCharacterRange: charRange,
                color: color
            )
        }
    }

    private func drawFindHighlights(storage: NSTextStorage, visible: NSRange, origin: NSPoint, in context: CGContext) {
        let inactiveFill = MorphMarkdownInk.findMatchFill.cgColor
        let inactiveStroke = MorphMarkdownInk.findMatchStroke.cgColor
        let activeFill = MorphMarkdownInk.findActiveFill.cgColor
        let hPad = Self.findHorizontalPadding
        let vPad = Self.findVerticalPadding
        let totalLength = storage.length

        for highlight in findHighlights {
            let lower = max(0, highlight.range.lowerBound)
            let upper = min(totalLength, highlight.range.upperBound)
            guard lower < upper else { continue }
            let charRange = NSRange(location: lower, length: upper - lower)
            guard NSIntersectionRange(charRange, visible).length > 0 else { continue }

            let matchGlyphs = glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
            guard matchGlyphs.length > 0 else { continue }

            enumerateLineFragments(forGlyphRange: matchGlyphs) { _, usedRect, container, lineGlyphs, _ in
                let piece = NSIntersectionRange(lineGlyphs, matchGlyphs)
                guard piece.length > 0 else { return }
                let bounds = self.boundingRect(forGlyphRange: piece, in: container)
                let box = CGRect(
                    x: origin.x + bounds.minX - hPad,
                    y: origin.y + usedRect.minY - vPad,
                    width: max(0, bounds.width + hPad * 2),
                    height: usedRect.height + vPad * 2
                )
                guard box.width > 0, box.height > 0 else { return }
                let radius = min(Self.findRadius, box.width * 0.5, box.height * 0.5)
                let path = CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)
                context.addPath(path)
                context.setFillColor(highlight.isActive ? activeFill : inactiveFill)
                context.fillPath()
                if !highlight.isActive {
                    context.addPath(path)
                    context.setStrokeColor(inactiveStroke)
                    context.setLineWidth(0.75)
                    context.strokePath()
                }
            }
        }
    }

    private func drawPills(storage: NSTextStorage, visible: NSRange, origin: NSPoint, in context: CGContext) {
        let hPad = Self.pillHorizontalPadding
        let vPad = Self.pillVerticalPadding
        let batchPath = CGMutablePath()
        var hasPills = false

        storage.enumerateAttribute(.morphInlineCode, in: visible) { value, clipped, _ in
            guard let chip = value as? MorphInlineCodeChip else { return }
            var span = clipped
            _ = storage.attribute(.morphInlineCode, at: clipped.location, longestEffectiveRange: &span, in: NSRange(location: 0, length: storage.length))
            let spanGlyphs = glyphRange(forCharacterRange: span, actualCharacterRange: nil)
            let lastGlyph = NSMaxRange(spanGlyphs) - 1

            enumerateLineFragments(forGlyphRange: spanGlyphs) { lineRect, _, container, lineGlyphs, _ in
                let piece = NSIntersectionRange(lineGlyphs, spanGlyphs)
                guard piece.length > 0 else { return }
                let bounds = self.boundingRect(forGlyphRange: piece, in: container)
                let baseline = lineRect.minY + self.location(forGlyphAt: piece.location).y
                let endsHere = NSMaxRange(piece) - 1 == lastGlyph
                let right = endsHere ? bounds.maxX - chip.trailingTrim : bounds.maxX + hPad
                let pill = CGRect(
                    x: origin.x + bounds.minX - hPad,
                    y: origin.y + baseline - chip.ascent - vPad,
                    width: max(0, right - bounds.minX + hPad),
                    height: chip.ascent + chip.descent + vPad * 2
                )
                guard pill.width > 0, pill.height > 0 else { return }
                let radius = min(Self.pillRadius, pill.width * 0.5, pill.height * 0.5)
                batchPath.addRoundedRect(in: pill, cornerWidth: radius, cornerHeight: radius)
                hasPills = true
            }
        }

        guard hasPills else { return }
        context.addPath(batchPath)
        context.setFillColor(MorphMarkdownInk.inlineCodeFill.cgColor)
        context.fillPath()
        context.addPath(batchPath)
        context.setStrokeColor(MorphMarkdownInk.inlineCodeStroke.cgColor)
        context.setLineWidth(0.75)
        context.strokePath()
    }

    private func drawRules(storage: NSTextStorage, visible: NSRange, origin: NSPoint, in context: CGContext) {
        context.setFillColor(MorphMarkdownInk.rule.cgColor)
        storage.enumerateAttribute(.morphRule, in: visible) { value, range, _ in
            guard value != nil, let container = textContainers.first else { return }
            let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return }
            let used = lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            let style = storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
            let start = style?.headIndent ?? 0
            context.fill(CGRect(
                x: origin.x + start,
                y: origin.y + used.minY + 2,
                width: max(0, container.size.width - start),
                height: 1
            ))
        }
    }

    /// A 2-point bar down the left of each quote, from its first line's top to its last line's bottom.
    private func drawQuoteBars(storage: NSTextStorage, origin: NSPoint, in context: CGContext) {
        guard hasQuotes else { return }
        let containerWidth = textContainers.first?.size.width ?? 0
        let bars: [(level: Int, rect: CGRect)]
        if let cached = cachedQuoteBars, abs(cachedQuoteBarWidth - containerWidth) < 0.01 {
            bars = cached
        } else {
            var extents: [Int: (level: Int, rect: CGRect)] = [:]
            storage.enumerateAttribute(.morphQuote, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                guard let mark = value as? MorphQuoteMark else { return }
                let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                guard glyphs.length > 0 else { return }
                var lines = CGRect.null
                enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, _, _ in
                    lines = lines.union(used)
                }
                for (level, id) in mark.ids.enumerated() {
                    let existing = extents[id]?.rect ?? .null
                    extents[id] = (level, existing.union(lines))
                }
            }
            let computed = extents.values.filter { !$0.rect.isNull }
            cachedQuoteBars = computed
            cachedQuoteBarWidth = containerWidth
            bars = computed
        }
        guard !bars.isEmpty else { return }
        let clip = context.boundingBoxOfClipPath
        context.setFillColor(MorphMarkdownInk.quoteBar.cgColor)
        for extent in bars {
            let barRect = CGRect(
                x: origin.x + CGFloat(extent.level) * 12,
                y: origin.y + extent.rect.minY,
                width: 2,
                height: extent.rect.height
            )
            if clip.isNull || clip.intersects(barRect) {
                context.fill(barRect)
            }
        }
    }
}

// MARK: Task checkbox

/// The task checkbox, drawn like `Image(systemName:)` at 12 points medium on the text's first baseline.
final class MorphCheckboxAttachmentCell: NSTextAttachmentCell {
    nonisolated static let size = NSSize(width: 14, height: 13)
    let checked: Bool

    init(checked: Bool) {
        self.checked = checked
        super.init(imageCell: nil)
    }

    required init(coder: NSCoder) {
        self.checked = false
        super.init(coder: coder)
    }

    override nonisolated func cellSize() -> NSSize {
        Self.size
    }

    override nonisolated func cellBaselineOffset() -> NSPoint {
        // The symbol's baseline sits 2 points above its bottom edge.
        NSPoint(x: 0, y: -2)
    }

    override func wantsToTrackMouse() -> Bool {
        false
    }

    @MainActor
    private static var cachedImages: [Int: NSImage] = [:]

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        let appearance = controlView?.effectiveAppearance ?? NSAppearance.currentDrawing()
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let cacheKey = (checked ? 2 : 0) | (isDark ? 1 : 0)
        let tinted: NSImage
        if let hit = Self.cachedImages[cacheKey] {
            tinted = hit
        } else {
            let name = checked ? "checkmark.square.fill" : "square"
            guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .medium)) else { return }
            var ink = checked ? MorphMarkdownInk.primary : MorphMarkdownInk.secondary
            appearance.performAsCurrentDrawingAppearance {
                ink = ink.usingColorSpace(.sRGB) ?? ink
            }
            let built = NSImage(size: symbol.size, flipped: false) { rect in
                symbol.draw(in: rect)
                ink.set()
                rect.fill(using: .sourceIn)
                return true
            }
            Self.cachedImages[cacheKey] = built
            tinted = built
        }
        tinted.draw(in: cellFrame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

// MARK: Offscreen Unbounded Measurer

/// Reusable offscreen TextKit 1 stack for unbounded (`proposal.width == nil` / `>= 99_000`) SwiftUI
/// `sizeThatFits` probes so measuring ideal width never mutates a live host's `textContainer.size` or triggers 2× `ensureLayout`.
@MainActor
private final class MorphMarkdownUnboundedMeasurer {
    static let shared = MorphMarkdownUnboundedMeasurer()

    private let storage = NSTextStorage()
    private let layoutManager = MorphMarkdownLayoutManager()
    private let textContainer = NSTextContainer(size: NSSize(width: 100_000, height: CGFloat.greatestFiniteMagnitude))

    private init() {
        storage.addLayoutManager(layoutManager)
        textContainer.widthTracksTextView = false
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)
    }

    func measure(attributed: NSAttributedString, hasQuotes: Bool, width: CGFloat, displayScale: CGFloat) -> CGSize {
        let scale = max(1, displayScale)
        layoutManager.pixelScale = scale
        layoutManager.hasQuotes = hasQuotes
        if textContainer.size.width != width {
            textContainer.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        }
        storage.setAttributedString(attributed)
        layoutManager.ensureLayout(for: textContainer)
        var maxX: CGFloat = 0
        var maxY: CGFloat = 0
        let totalGlyphs = layoutManager.numberOfGlyphs
        if totalGlyphs > 0 {
            let glyphs = NSRange(location: 0, length: totalGlyphs)
            layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, _, _ in
                maxX = max(maxX, used.maxX)
                maxY = max(maxY, used.maxY)
            }
        }
        if layoutManager.extraLineFragmentTextContainer != nil {
            maxY = max(maxY, layoutManager.extraLineFragmentRect.maxY)
        }
        storage.setAttributedString(NSAttributedString())
        return CGSize(
            width: (maxX * scale).rounded(.up) / scale,
            height: (maxY * scale - 0.001).rounded(.up) / scale
        )
    }
}

// MARK: Text view

/// The read-only text view: selects, copies plain text, quotes Markdown, follows links and hands typing back to the
/// composer.
final class MorphMarkdownNSTextView: NSTextView {
    static let findBarFieldIdentifier = NSUserInterfaceItemIdentifier("morph.code.findBar.field")

    private(set) var content: MorphSelectableMarkdownContent?
    /// Puts a quoted selection in the composer; text views outside a conversation have none and offer no Quote.
    var quoteAction: MorphQuoteSelectionAction? {
        didSet {
            if quoteAction == nil && askInSideChat == nil {
                MorphQuoteButton.shared.hide(for: self)
            } else if MorphQuoteButton.shared.owner === self {
                updateQuoteButton()
            }
        }
    }
    var quoteSource: MorphQuoteSource?
    /// Segment identifier matching `MorphMarkdownSelectableSegment.id`, used to lock ⌘F onto the selected occurrence.
    var segmentId: Int?
    /// Whether a drag is selecting, when the Quote button waits for the mouse to come up.
    private var isTrackingMouse = false
    /// Selection range applied programmatically by clicking a sent quote card; suppresses the floating Quote bar
    /// until the member modifies the selection themselves.
    private var suppressedQuoteSelectionRange: NSRange?
    /// Invoked after `resignFirstResponder()` succeeds so `MorphMarkdownHostView` can return to cached static layers.
    var onDidResignFirstResponder: (() -> Void)?
    private let cursorGuard = MorphMacTextViewCursorGuard()
    private var appliedFindHighlights: [CodeFindRange] = []
    private var lastFocusedFindToken = 0
    private var pendingFindFocus: (range: NSRange, token: Int, alwaysCenter: Bool)?
    private var cachedSelectionRanges: [NSRange] = []
    private var cachedHasQuoteableSelection: Bool?

    private func invalidateSelectionCapabilityCache() {
        cachedHasQuoteableSelection = nil
        cachedSelectionRanges = []
    }

    private func resolveHasQuoteableSelection() -> Bool {
        let ranges = selectedRanges.map(\.rangeValue)
        guard ranges.contains(where: { $0.length > 0 }) else {
            cachedSelectionRanges = ranges
            cachedHasQuoteableSelection = false
            return false
        }
        if let cached = cachedHasQuoteableSelection, cachedSelectionRanges == ranges {
            return cached
        }
        let nonEmpty = !CodeQuote.normalized(selectedMarkdownText).isEmpty
        cachedSelectionRanges = ranges
        cachedHasQuoteableSelection = nonEmpty
        return nonEmpty
    }

    func syncContentReference(_ newContent: MorphSelectableMarkdownContent?) {
        content = newContent
        invalidateSelectionCapabilityCache()
    }

    func setContent(_ newContent: MorphSelectableMarkdownContent) {
        guard newContent !== content else { return }
        content = newContent
        invalidateSelectionCapabilityCache()
        (layoutManager as? MorphMarkdownLayoutManager)?.hasQuotes = newContent.hasQuotes
        textStorage?.setAttributedString(newContent.attributed)
        if !appliedFindHighlights.isEmpty {
            applyFindHighlightsToLayoutManager(appliedFindHighlights)
        }
    }

    func setFindHighlights(_ ranges: [CodeFindRange], focusToken: Int, alwaysCenter: Bool) {
        if ranges != appliedFindHighlights {
            appliedFindHighlights = ranges
            applyFindHighlightsToLayoutManager(ranges)
        }
        if focusToken > 0, focusToken != lastFocusedFindToken,
           let active = ranges.first(where: \.isActive),
           let clamped = clampedNSRange(active.range) {
            pendingFindFocus = (clamped, focusToken, alwaysCenter)
            flushPendingFindFocusIfReady()
        } else if focusToken == 0 {
            pendingFindFocus = nil
        }
    }

    private func applyFindHighlightsToLayoutManager(_ ranges: [CodeFindRange]) {
        guard let mdLayout = layoutManager as? MorphMarkdownLayoutManager,
              let storage = textStorage else { return }
        mdLayout.findHighlights = ranges
        let whole = NSRange(location: 0, length: storage.length)
        if whole.length > 0 {
            mdLayout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: whole)
            for item in ranges where item.isActive {
                if let clamped = clampedNSRange(item.range) {
                    mdLayout.addTemporaryAttributes(
                        [.foregroundColor: MorphMarkdownInk.findActiveInk],
                        forCharacterRange: clamped
                    )
                }
            }
        }
        needsDisplay = true
    }

    private func clampedNSRange(_ range: Range<Int>) -> NSRange? {
        guard let length = textStorage?.length, length > 0 else { return nil }
        let lower = max(0, min(range.lowerBound, length))
        let upper = max(lower, min(range.upperBound, length))
        guard lower < upper else { return nil }
        return NSRange(location: lower, length: upper - lower)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            flushPendingFindFocusIfReady()
        }
    }

    private func flushPendingFindFocusIfReady() {
        guard window != nil, let pending = pendingFindFocus, pending.token != lastFocusedFindToken else { return }
        let targetToken = pending.token
        let targetRange = pending.range
        let alwaysCenter = pending.alwaysCenter
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.window != nil,
                  self.pendingFindFocus?.token == targetToken,
                  self.lastFocusedFindToken != targetToken,
                  let layoutManager = self.layoutManager,
                  let textContainer = self.textContainer,
                  let storage = self.textStorage,
                  targetRange.location < storage.length else { return }
            self.lastFocusedFindToken = targetToken
            self.pendingFindFocus = nil

            let safeLength = min(targetRange.length, storage.length - targetRange.location)
            guard safeLength > 0 else { return }
            let safeRange = NSRange(location: targetRange.location, length: safeLength)
            layoutManager.ensureLayout(for: textContainer)
            let glyphs = layoutManager.glyphRange(forCharacterRange: safeRange, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return }
            var rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
            let used = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            if rect.height < used.height {
                rect.origin.y = min(rect.origin.y, used.minY)
                rect.size.height = max(rect.size.height, used.height)
            }
            rect.origin.x += self.textContainerOrigin.x
            rect.origin.y += self.textContainerOrigin.y
            MorphAppKitScroll.scrollRectToVisibleCenter(rect, in: self, alwaysCenter: alwaysCenter)
        }
    }

    /// The text's size at `width`, measured on this view's own container so drawing reuses the layout.
    func fittingSize(width: CGFloat, displayScale: CGFloat) -> CGSize {
        let scale = max(1, displayScale)
        let width = (width * scale).rounded() / scale
        let key = MorphSelectableMarkdownContent.SizeKey(width: width, scale: scale)
        guard let layoutManager = layoutManager as? MorphMarkdownLayoutManager, let textContainer else { return .zero }
        // Even a cached size needs the grid set here, or this view would draw on another grid than it was sized on.
        layoutManager.pixelScale = scale
        if let size = content?.cachedSize(for: key) {
            return size
        }
        let isUnbounded = width >= 99_000
        if isUnbounded {
            let source = content?.attributed ?? textStorage ?? NSAttributedString()
            let size = MorphMarkdownUnboundedMeasurer.shared.measure(
                attributed: source,
                hasQuotes: content?.hasQuotes ?? layoutManager.hasQuotes,
                width: width,
                displayScale: scale
            )
            if window?.inLiveResize != true {
                content?.storeSize(size, for: key)
            }
            return size
        }
        if textContainer.size.width != width {
            textContainer.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        }
        layoutManager.ensureLayout(for: textContainer)
        var maxX: CGFloat = 0
        var maxY: CGFloat = 0
        let glyphs = NSRange(location: 0, length: layoutManager.numberOfGlyphs)
        layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, _, _ in
            maxX = max(maxX, used.maxX)
            maxY = max(maxY, used.maxY)
        }
        let size = CGSize(
            width: (maxX * scale).rounded(.up) / scale,
            height: (maxY * scale - 0.001).rounded(.up) / scale
        )
        if window?.inLiveResize != true {
            content?.storeSize(size, for: key)
        }
        return size
    }

    // MARK: Selection

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            // One selection at a time across the conversation, as with SwiftUI text.
            suppressedQuoteSelectionRange = nil
            invalidateSelectionCapabilityCache()
            setSelectedRange(NSRange(location: selectedRange().location, length: 0))
            MorphQuoteButton.shared.hide(for: self)
            onDidResignFirstResponder?()
        }
        return resigned
    }

    override func mouseDown(with event: NSEvent) {
        suppressedQuoteSelectionRange = nil
        invalidateSelectionCapabilityCache()
        MorphQuoteButton.shared.hide(for: self)
        isTrackingMouse = true
        // NSTextView follows the drag in its own loop and returns once the mouse comes up.
        super.mouseDown(with: event)
        isTrackingMouse = false
        invalidateSelectionCapabilityCache()
        updateQuoteButton()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            MorphQuoteButton.shared.hide(for: self)
            cursorGuard.reset()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func addCursorRect(_ rect: NSRect, cursor object: NSCursor) {
        // Legacy cursor rects ignore sibling/overlay occlusion; cursorUpdate + mouseMoved handle hover cursors.
    }

    override func cursorUpdate(with event: NSEvent) {
        cursorGuard.handleCursorUpdate(in: self, event: event) { super.cursorUpdate(with: $0) }
    }

    override func mouseMoved(with event: NSEvent) {
        cursorGuard.handleMouseMoved(
            in: self,
            event: event,
            callSuperCursorUpdate: { super.cursorUpdate(with: $0) },
            callSuperMouseMoved: { super.mouseMoved(with: $0) }
        )
    }

    override func mouseExited(with event: NSEvent) {
        cursorGuard.handleMouseExited(in: self, event: event) { super.mouseExited(with: $0) }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        MorphQuoteButton.shared.reposition(for: self)
    }

    override func setNeedsDisplay(_ rect: NSRect, avoidAdditionalLayout flag: Bool) {
        super.setNeedsDisplay(
            MacMarkdownSelectionRenderingPolicy.expandedInvalidationRect(rect, bounds: bounds),
            avoidAdditionalLayout: flag
        )
    }

    /// Called when the selection changes. A drag waits for the mouse to come up; keys show the button at once.
    func selectionDidChange() {
        invalidateSelectionCapabilityCache()
        guard !isTrackingMouse else { return }
        updateQuoteButton()
    }

    private var hasFloatingSelectionAction: Bool {
        canQuoteSelection || canAskInSideChat
    }

    private func updateQuoteButton() {
        if let suppressed = suppressedQuoteSelectionRange {
            if selectedRange() == suppressed {
                MorphQuoteButton.shared.hide(for: self)
                return
            }
            suppressedQuoteSelectionRange = nil
        }
        if hasFloatingSelectionAction, window?.firstResponder === self {
            MorphQuoteButton.shared.show(for: self)
        } else {
            MorphQuoteButton.shared.hide(for: self)
        }
    }

    /// Highlights a quoted passage via native text selection without popping up the floating Quote bar.
    func selectQuotedPassage(_ range: NSRange) {
        guard let length = textStorage?.length, length > 0 else { return }
        let lower = max(0, min(range.location, length))
        let upper = max(lower, min(NSMaxRange(range), length))
        guard lower < upper else { return }
        let safe = NSRange(location: lower, length: upper - lower)
        suppressedQuoteSelectionRange = safe
        invalidateSelectionCapabilityCache()
        setSelectedRange(safe)
        MorphQuoteButton.shared.hide(for: self)
    }

    // MARK: Quoting

    /// Whether there is a selection to quote and a composer to quote it into.
    var canQuoteSelection: Bool {
        quoteAction != nil && resolveHasQuoteableSelection()
    }

    private func makeQuoteFromSelection(text: String) -> CodeQuote {
        let primarySelection = selectedRanges.map(\.rangeValue).first(where: { $0.length > 0 })
        return CodeQuote(
            text: text,
            sourceMessageId: quoteSource?.messageId,
            sourceKind: quoteSource?.kind,
            sourceBlockId: quoteSource?.blockId,
            sourceSegmentId: primarySelection != nil ? segmentId : nil,
            sourceUtf16Start: primarySelection?.location,
            sourceUtf16Length: primarySelection?.length
        )
    }

    /// Puts the selection in the composer as a quote, from the Quote button, the context menu or Cmd+L.
    @objc func quoteSelection(_ sender: Any?) {
        guard let quoteAction else { return }
        let text = CodeQuote.normalized(selectedMarkdownText)
        guard !text.isEmpty else { return }
        MorphQuoteButton.shared.hide(for: self)
        quoteAction(makeQuoteFromSelection(text: text))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        if let url = webLink(at: event) {
            insertWebLinkItems(for: url, into: menu)
        }
        var index = 0
        if canQuoteSelection {
            let item = NSMenuItem(title: L("Quote in Reply"), action: #selector(quoteSelection(_:)), keyEquivalent: "l")
            item.keyEquivalentModifierMask = .command
            item.target = self
            menu.insertItem(item, at: index)
            index += 1
        }
        if canAskInSideChat {
            let item = NSMenuItem(title: L("Ask in Side Chat"), action: #selector(askSelectionInSideChat(_:)), keyEquivalent: "l")
            item.keyEquivalentModifierMask = [.command, .shift]
            item.target = self
            item.image = NSImage(systemSymbolName: "bubble.left.and.bubble.right", accessibilityDescription: nil)
            menu.insertItem(item, at: index)
            index += 1
        }
        if index > 0 {
            menu.insertItem(.separator(), at: index)
        }
        return menu
    }

    // MARK: Links

    /// Opens a web link in Morph's browser panel; without it a link offers only the external browser.
    var openLinkInMorph: MorphOpenLinkInMorphAction?

    /// The web address under the pointer, when the click lands on a link's text.
    private func webLink(at event: NSEvent) -> URL? {
        guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let origin = textContainerOrigin
        let containerPoint = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        var fraction: CGFloat = 0
        let glyph = layoutManager.glyphIndex(for: containerPoint, in: textContainer, fractionOfDistanceThroughGlyph: &fraction)
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
        guard glyphRect.contains(containerPoint) else { return nil }
        let index = layoutManager.characterIndexForGlyph(at: glyph)
        guard index < storage.length else { return nil }
        let value = storage.attribute(.link, at: index, effectiveRange: nil)
        guard let url = (value as? URL) ?? (value as? String).flatMap(URL.init(string:)),
              MorphLinkDetection.isWebURL(url) else { return nil }
        return url
    }

    /// Puts Open in Morph and Open in External Browser where AppKit's own Open Link sits, as Codex does. AppKit's
    /// Copy Link and Open With stay.
    private func insertWebLinkItems(for url: URL, into menu: NSMenu) {
        func selectorName(_ item: NSMenuItem) -> String? { item.action.map(NSStringFromSelector) }
        var index = 0
        let systemOpen = menu.items.firstIndex { selectorName($0) == "_openLinkFromMenu:" }
        if let systemOpen {
            menu.removeItem(at: systemOpen)
            index = systemOpen
        }
        var items: [NSMenuItem] = []
        if openLinkInMorph != nil {
            let item = NSMenuItem(title: L("Open in Morph"), action: #selector(openLinkInMorphFromMenu(_:)), keyEquivalent: "")
            item.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: nil)
            items.append(item)
        }
        let external = NSMenuItem(title: L("Open in External Browser"), action: #selector(openLinkExternallyFromMenu(_:)), keyEquivalent: "")
        external.image = NSImage(systemSymbolName: "arrow.up.right.square", accessibilityDescription: nil)
        items.append(external)
        if !menu.items.contains(where: { selectorName($0) == "copyLink:" }) {
            items.append(NSMenuItem(title: L("Copy Link"), action: #selector(copyLinkFromMenu(_:)), keyEquivalent: ""))
        }
        for item in items {
            item.target = self
            item.representedObject = url
            menu.insertItem(item, at: index)
            index += 1
        }
        if systemOpen == nil, menu.items.count > index, !menu.items[index].isSeparatorItem {
            menu.insertItem(.separator(), at: index)
        }
    }

    @objc private func openLinkInMorphFromMenu(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        openLinkInMorph?(url)
    }

    @objc private func openLinkExternallyFromMenu(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        MorphLinkOpener.openExternally(url)
    }

    @objc private func copyLinkFromMenu(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        MorphClipboard.copy(url.absoluteString)
    }

    // MARK: Ask in Side Chat

    /// Asks about the selection in the thread's side chat, when the conversation offers it.
    var askInSideChat: MorphAskInSideChatAction? {
        didSet {
            if quoteAction == nil && askInSideChat == nil {
                MorphQuoteButton.shared.hide(for: self)
            } else if MorphQuoteButton.shared.owner === self {
                updateQuoteButton()
            }
        }
    }

    var canAskInSideChat: Bool {
        askInSideChat != nil && resolveHasQuoteableSelection()
    }

    @objc func askSelectionInSideChat(_ sender: Any?) {
        guard let askInSideChat else { return }
        let text = CodeQuote.normalized(selectedMarkdownText)
        guard !text.isEmpty else { return }
        MorphQuoteButton.shared.hide(for: self)
        askInSideChat(makeQuoteFromSelection(text: text))
    }

    /// Where the Quote button sits: beside the end of the selection, in window coordinates. Nil once the end has
    /// scrolled out of sight.
    func quoteButtonAnchor() -> NSRect? {
        guard let layoutManager, let textContainer, let storage = textStorage else { return nil }
        let selection = selectedRange()
        guard selection.length > 0 else { return nil }
        let text = storage.string as NSString
        // The last drawn character, not a line break the selection ends with.
        var last = NSMaxRange(selection) - 1
        while last > selection.location, Self.isLineBreak(text.character(at: last)) {
            last -= 1
        }
        let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: last, length: 1), actualCharacterRange: nil)
        guard glyphs.length > 0 else { return nil }
        var rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        // The whole line's box, so the button lines up with the line rather than with one glyph's ink.
        let used = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
        rect.origin.y = used.minY
        rect.size.height = used.height
        rect.origin.x += textContainerOrigin.x
        rect.origin.y += textContainerOrigin.y
        guard visibleRect.intersects(rect) else { return nil }
        return convert(rect, to: nil)
    }

    private static func isLineBreak(_ unit: unichar) -> Bool {
        unit == 0x0A || unit == 0x2028 || unit == 0x2029 || unit == 0x200B
    }

    /// The selection as Markdown, as the answer was written: list markers, headings, quotes, inline code, bold,
    /// italic, strikethrough and links spelled out again.
    var selectedMarkdownText: String {
        guard let storage = textStorage else { return "" }
        return MorphSelectableTextExtraction.markdownText(
            in: selectedRanges.map(\.rangeValue),
            of: storage,
            formatLink: Self.formatMarkdownLink
        )
    }

    /// The Markdown for part of the text, line by line so each line gets its quote and heading marks.
    static func markdown(in range: NSRange, of storage: NSAttributedString) -> String {
        MorphSelectableTextExtraction.markdownText(
            in: range,
            of: storage,
            formatLink: formatMarkdownLink
        )
    }

    private static func formatMarkdownLink(_ link: URL) -> String {
        MorphFileLink.markdownDestination(for: link)
    }

    /// The selection as searchable text: excludes drawn list markers (`morphCopyText`) and rules so triple-clicking
    /// a bullet/task line and pressing ⌘F still matches the visible line content.
    var selectedSearchText: String {
        guard let storage = textStorage else { return "" }
        return MorphSelectableTextExtraction.searchText(in: selectedRanges.map(\.rangeValue), of: storage)
    }

    /// The selection as plain text: drawn list markers become Markdown markers, rules `---`.
    var selectedPlainText: String {
        guard let storage = textStorage else { return "" }
        return MorphSelectableTextExtraction.plainText(in: selectedRanges.map(\.rangeValue), of: storage)
    }

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [.string]
    }

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string else { return false }
        return pboard.setString(selectedPlainText, forType: .string)
    }

    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard types.contains(.string) else { return false }
        pboard.declareTypes([.string], owner: nil)
        return pboard.setString(selectedPlainText, forType: .string)
    }

    // MARK: Drops and keys

    /// Leaves drops to the conversation, which takes dragged images for the composer.
    override func updateDragTypeRegistration() {
        unregisterDraggedTypes()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            setSelectedRange(NSRange(location: selectedRange().location, length: 0))
            window?.makeFirstResponder(nil)
            return
        }
        // Typing while an answer holds the focus goes to the composer, as it would if the answer were plain SwiftUI.
        if Self.isTyping(event), let composer = composerTextView() {
            window?.makeFirstResponder(composer)
            composer.keyDown(with: event)
            return
        }
        super.keyDown(with: event)
    }

    private static func isTyping(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifiers.isDisjoint(with: [.command, .control]),
              let characters = event.characters, !characters.isEmpty else { return false }
        return characters.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F && !(0xF700...0xF8FF).contains(scalar.value)
        }
    }

    private func composerTextView() -> NSTextView? {
        guard let root = window?.contentView else { return nil }
        var composers: [MorphComposerNSTextView] = []
        Self.collectComposers(in: root, into: &composers)
        guard composers.count > 1 else { return composers.first }
        // A window can hold two conversations, the thread's and its side chat's: typing goes to the composer under
        // this answer, the one whose column it shares.
        let midX = convert(bounds, to: nil).midX
        return composers.first { composer in
            let frame = composer.convert(composer.bounds, to: nil)
            return frame.minX <= midX && midX <= frame.maxX
        } ?? composers.first
    }

    private static func collectComposers(in view: NSView, into composers: inout [MorphComposerNSTextView]) {
        if let composer = view as? MorphComposerNSTextView, !composer.isHiddenOrHasHiddenAncestor, composer.isEditable {
            composers.append(composer)
            return
        }
        for subview in view.subviews {
            collectComposers(in: subview, into: &composers)
        }
    }

    /// The text selected in an answer of the key window, for ⌥⌘S to take along into a side chat.
    @MainActor
    static func keyWindowSelection() -> String? {
        guard let textView = NSApp.keyWindow?.firstResponder as? MorphMarkdownNSTextView else { return nil }
        let text = CodeQuote.normalized(textView.selectedMarkdownText)
        return text.isEmpty ? nil : text
    }

    /// Whether `responder` is the conversation find bar's own search field (or its field editor).
    @MainActor
    static func isFindBarResponder(_ responder: NSResponder?) -> Bool {
        if let view = responder as? NSView, view.identifier == findBarFieldIdentifier {
            return true
        }
        if let textView = responder as? NSTextView,
           let field = textView.delegate as? NSTextField,
           field.identifier == findBarFieldIdentifier {
            return true
        }
        return false
    }

    /// Captures the currently selected text in the key window (outside the find bar itself) to prefill ⌘F.
    /// Supports prose (`MorphMarkdownNSTextView`), editable text views, and SwiftUI `.textSelection(.enabled)`
    /// blocks (code blocks, tables, and request bubbles) without touching `NSPasteboard.general`.
    @MainActor
    static func keyWindowFindSelection() -> CodeThreadFindSelection? {
        guard let window = NSApp.keyWindow, let responder = window.firstResponder else { return nil }
        guard !isFindBarResponder(responder) else { return nil }

        // 1. Assistant Markdown prose text view: includes exact message, segment, and UTF-16 range.
        if let mdView = responder as? MorphMarkdownNSTextView {
            let raw = mdView.selectedSearchText
            guard let normalized = CodeThreadFind.normalizeSelectionForFind(raw) else { return nil }
            let sel = mdView.selectedRange()
            let range = sel.length > 0 ? sel.location..<(sel.location + sel.length) : nil
            return CodeThreadFindSelection(
                text: normalized,
                sourceMessageId: mdView.quoteSource?.messageId,
                sourceSegmentId: mdView.segmentId,
                sourceUTF16Range: range
            )
        }

        // 2. Any other AppKit NSTextView (e.g. composer or sheet text view).
        if let textView = responder as? NSTextView, let storage = textView.textStorage {
            let nsString = storage.string as NSString
            var pieces: [String] = []
            for value in textView.selectedRanges {
                let r = value.rangeValue
                guard r.length > 0, NSMaxRange(r) <= nsString.length else { continue }
                pieces.append(nsString.substring(with: r))
            }
            if let normalized = CodeThreadFind.normalizeSelectionForFind(pieces.joined(separator: "\n")) {
                return CodeThreadFindSelection(text: normalized)
            }
        }

        // 3. Accessibility selected text exposed by SwiftUI selectable text views.
        if let view = responder as? NSView,
           let selected = view.accessibilitySelectedText(),
           let normalized = CodeThreadFind.normalizeSelectionForFind(selected) {
            return CodeThreadFindSelection(text: normalized)
        }
        if let focusedAX = window.accessibilityFocusedUIElement as? NSAccessibilityProtocol,
           let selected = focusedAX.accessibilitySelectedText(),
           let normalized = CodeThreadFind.normalizeSelectionForFind(selected) {
            return CodeThreadFindSelection(text: normalized)
        }

        // 4. AppKit Services requestor into an ephemeral pasteboard (never pollutes the user's clipboard).
        var cursor: NSResponder? = responder
        while let current = cursor {
            if isFindBarResponder(current) { return nil }
            if let requestor = current.validRequestor(forSendType: .string, returnType: nil) as? NSServicesMenuRequestor {
                let temp = NSPasteboard.withUniqueName()
                defer { temp.releaseGlobally() }
                if requestor.writeSelection?(to: temp, types: [.string]) == true,
                   let raw = temp.string(forType: .string),
                   let normalized = CodeThreadFind.normalizeSelectionForFind(raw) {
                    return CodeThreadFindSelection(text: normalized)
                }
                break
            }
            cursor = current.nextResponder
        }

        return nil
    }

    /// Captures selected read-only text outside `MorphMarkdownNSTextView` (such as code blocks, tables, request
    /// bubbles, or file previews rendered with SwiftUI `.textSelection(.enabled)`) for ⇧⌘L without touching
    /// `NSPasteboard.general`. Editable fields, the find bar, and terminals are excluded.
    @MainActor
    static func keyWindowNonEditableSelection() -> String? {
        guard let window = NSApp.keyWindow, let responder = window.firstResponder else { return nil }
        guard !isFindBarResponder(responder) else { return nil }
        if responder is MorphMarkdownNSTextView || responder is MorphInteractiveTerminalNSView || responder is NSTextField {
            return nil
        }
        if let textView = responder as? NSTextView {
            guard !textView.isEditable, let storage = textView.textStorage else { return nil }
            let nsString = storage.string as NSString
            var pieces: [String] = []
            for value in textView.selectedRanges {
                let r = value.rangeValue
                guard r.length > 0, NSMaxRange(r) <= nsString.length else { continue }
                pieces.append(nsString.substring(with: r))
            }
            let normalized = CodeQuote.normalized(pieces.joined(separator: "\n"))
            return normalized.isEmpty ? nil : normalized
        }

        if let view = responder as? NSView,
           let selected = view.accessibilitySelectedText() {
            let normalized = CodeQuote.normalized(selected)
            if !normalized.isEmpty { return normalized }
        }
        if let focusedAX = window.accessibilityFocusedUIElement as? NSAccessibilityProtocol,
           let selected = focusedAX.accessibilitySelectedText() {
            let normalized = CodeQuote.normalized(selected)
            if !normalized.isEmpty { return normalized }
        }

        var cursor: NSResponder? = responder
        while let current = cursor {
            if isFindBarResponder(current) { return nil }
            if let textView = current as? NSTextView, textView.isEditable { return nil }
            if current is NSTextField || current is MorphInteractiveTerminalNSView { return nil }
            if let requestor = current.validRequestor(forSendType: .string, returnType: nil) as? NSServicesMenuRequestor {
                let temp = NSPasteboard.withUniqueName()
                defer { temp.releaseGlobally() }
                if requestor.writeSelection?(to: temp, types: [.string]) == true,
                   let raw = temp.string(forType: .string) {
                    let normalized = CodeQuote.normalized(raw)
                    if !normalized.isEmpty { return normalized }
                }
                break
            }
            cursor = current.nextResponder
        }

        return nil
    }
}

// MARK: Quote button

/// In-window presentation state for the floating Liquid Glass selection capsule (`Quote` | `Side Chat`).
/// Rendered inside `.morphDialogHost()` so SwiftUI `.glassEffect(.regular.interactive(), in: Capsule())` refracts
/// the live conversation prose directly behind it without ever clipping at `NSTextView` bounds.
@MainActor
@Observable
final class MorphQuoteOverlayState {
    static let shared = MorphQuoteOverlayState()

    struct Presentation: Equatable {
        let windowNumber: Int
        let segments: [CodeQuoteBarSegment]
        /// Anchor line rect in top-left window content coordinates.
        let anchorRect: CGRect
        /// Visible bounds of the text view in top-left window content coordinates.
        let visibleRect: CGRect
        /// Content size of the host window.
        let containerSize: CGSize
    }

    var presentation: Presentation?
    var resetInteractionSerial: Int = 0
}

/// Manages the floating selection bar (`Quote` | `Side Chat`) beside a prose selection and routes ⌘L / ⇧⌘L.
@MainActor
final class MorphQuoteButton: NSObject {
    static let shared = MorphQuoteButton()

    /// The text view whose selection the bar acts on, also what ⌘L and ⇧⌘L target.
    private(set) weak var owner: MorphMarkdownNSTextView?
    private weak var observedClipView: NSView?
    private weak var observedWindow: NSWindow?
    private var cachedSegments: [CodeQuoteBarSegment] = []

    func show(for textView: MorphMarkdownNSTextView) {
        let canQuote = textView.canQuoteSelection
        let canAsk = textView.canAskInSideChat
        let segments = CodeSideChatQuotePolicy.floatingBarSegments(
            canQuote: canQuote,
            canAskInSideChat: canAsk
        )
        guard !segments.isEmpty else {
            hide(for: textView)
            return
        }
        cachedSegments = segments
        setOwner(textView, canQuote: canQuote, canAskInSideChat: canAsk)
        updateGeometry(for: textView)
        observe(textView)
    }

    func hide(for textView: MorphMarkdownNSTextView?) {
        guard textView == nil || textView === owner else { return }
        if MorphQuoteOverlayState.shared.presentation != nil {
            MorphQuoteOverlayState.shared.presentation = nil
            MorphQuoteOverlayState.shared.resetInteractionSerial &+= 1
        }
        stopObserving()
        if let textView, textView.window?.firstResponder === textView {
            let canQuote = textView.canQuoteSelection
            let canAsk = textView.canAskInSideChat
            if canQuote || canAsk {
                // Out of sight, the selection can still be quoted with ⌘L or ⇧⌘L.
                cachedSegments = CodeSideChatQuotePolicy.floatingBarSegments(
                    canQuote: canQuote,
                    canAskInSideChat: canAsk
                )
                setOwner(textView, canQuote: canQuote, canAskInSideChat: canAsk)
                return
            }
        }
        cachedSegments = []
        setOwner(nil, canQuote: false, canAskInSideChat: false)
    }

    /// Follows the selection when the text view moves or resizes under it without re-extracting Markdown.
    func reposition(for textView: MorphMarkdownNSTextView) {
        guard textView === owner, MorphQuoteOverlayState.shared.presentation != nil else { return }
        updateGeometry(for: textView)
    }

    private func updateGeometry(for textView: MorphMarkdownNSTextView) {
        guard !cachedSegments.isEmpty,
              let window = textView.window,
              let contentView = window.contentView,
              let anchor = textView.quoteButtonAnchor() else {
            if MorphQuoteOverlayState.shared.presentation != nil {
                MorphQuoteOverlayState.shared.presentation = nil
                MorphQuoteOverlayState.shared.resetInteractionSerial &+= 1
            }
            return
        }
        let containerSize = contentView.bounds.size
        let anchorInContent = topLeftRect(windowRect: anchor, in: contentView)
        let visibleInWindow = textView.convert(textView.visibleRect, to: nil)
        let visibleInContent = topLeftRect(windowRect: visibleInWindow, in: contentView)
        let next = MorphQuoteOverlayState.Presentation(
            windowNumber: window.windowNumber,
            segments: cachedSegments,
            anchorRect: anchorInContent,
            visibleRect: visibleInContent,
            containerSize: containerSize
        )
        if MorphQuoteOverlayState.shared.presentation != next {
            MorphQuoteOverlayState.shared.presentation = next
        }
    }

    /// Quotes the selection the button stands beside, or the one ⌘L reaches.
    func quote() {
        owner?.quoteSelection(nil)
    }

    /// Quotes the selection into Side Chat, from the Side Chat button or ⇧⌘L.
    func askInSideChat() {
        owner?.askSelectionInSideChat(nil)
    }

    private func topLeftRect(windowRect: NSRect, in contentView: NSView) -> CGRect {
        let converted = contentView.convert(windowRect, from: nil)
        if contentView.isFlipped {
            return converted
        }
        let h = contentView.bounds.height
        return CGRect(
            x: converted.minX,
            y: h - converted.maxY,
            width: converted.width,
            height: converted.height
        )
    }

    private func setOwner(_ textView: MorphMarkdownNSTextView?, canQuote: Bool, canAskInSideChat: Bool) {
        owner = textView
        if MorphQuoteCommandState.shared.canQuote != canQuote {
            MorphQuoteCommandState.shared.canQuote = canQuote
        }
        if MorphQuoteCommandState.shared.canAskInSideChat != canAskInSideChat {
            MorphQuoteCommandState.shared.canAskInSideChat = canAskInSideChat
        }
    }

    // MARK: Following the selection

    private func observe(_ textView: MorphMarkdownNSTextView) {
        let center = NotificationCenter.default
        let clipView = textView.enclosingScrollView?.contentView
        if observedClipView !== clipView {
            if let observedClipView {
                center.removeObserver(self, name: NSView.boundsDidChangeNotification, object: observedClipView)
            }
            if let clipView {
                clipView.postsBoundsChangedNotifications = true
                center.addObserver(self, selector: #selector(followScroll), name: NSView.boundsDidChangeNotification, object: clipView)
            }
            observedClipView = clipView
        }
        if observedWindow !== textView.window {
            if let observedWindow {
                center.removeObserver(self, name: NSWindow.didResizeNotification, object: observedWindow)
                center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: observedWindow)
            }
            if let window = textView.window {
                center.addObserver(self, selector: #selector(followScroll), name: NSWindow.didResizeNotification, object: window)
                center.addObserver(self, selector: #selector(windowResignedKey), name: NSWindow.didResignKeyNotification, object: window)
            }
            observedWindow = textView.window
        }
    }

    private func stopObserving() {
        let center = NotificationCenter.default
        if let observedClipView {
            center.removeObserver(self, name: NSView.boundsDidChangeNotification, object: observedClipView)
        }
        if let observedWindow {
            center.removeObserver(self, name: NSWindow.didResizeNotification, object: observedWindow)
            center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: observedWindow)
        }
        observedClipView = nil
        observedWindow = nil
    }

    @objc private func followScroll() {
        guard let owner else { return }
        updateGeometry(for: owner)
    }

    @objc private func windowResignedKey() {
        MorphQuoteOverlayState.shared.presentation = nil
        MorphQuoteOverlayState.shared.resetInteractionSerial &+= 1
    }
}

/// Whether the focused selection can be quoted or sent to Side Chat, for the Chat menu's ⌘L / ⇧⌘L items.
@MainActor
@Observable
final class MorphQuoteCommandState {
    static let shared = MorphQuoteCommandState()
    var canQuote = false
    var canAskInSideChat = false
}

/// In-window SwiftUI overlay rendered by `MorphDialogHostModifier` so the floating selection capsule sits above
/// conversation prose with native Liquid Glass refraction and never clips at text view boundaries.
struct MorphQuoteBarOverlay: View {
    @State private var hostWindowNumber: Int?
    @State private var measuredSize: CGSize = CGSize(width: 172, height: CGFloat(MorphQuoteBarStyle.standard.height))
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let state = MorphQuoteOverlayState.shared
        let active = state.presentation.flatMap { pres in
            (hostWindowNumber == nil || pres.windowNumber == hostWindowNumber) ? pres : nil
        }
        ZStack(alignment: .topLeading) {
            Color.clear
                .allowsHitTesting(false)
                .background {
                    MorphQuoteOverlayWindowReader { num in
                        if hostWindowNumber != num {
                            hostWindowNumber = num
                        }
                    }
                }
            if let active {
                let origin = Self.placedOrigin(
                    barSize: measuredSize,
                    anchor: active.anchorRect,
                    visible: active.visibleRect,
                    containerSize: active.containerSize
                )
                MorphQuoteBarContentView(
                    segments: active.segments,
                    resetSerial: state.resetInteractionSerial
                ) { segment in
                    switch segment {
                    case .quote: MorphQuoteButton.shared.quote()
                    case .sideChat: MorphQuoteButton.shared.askInSideChat()
                    }
                }
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                    if size.width > 1, abs(size.width - measuredSize.width) > 0.5 || abs(size.height - measuredSize.height) > 0.5 {
                        measuredSize = size
                    }
                }
                .offset(x: origin.x, y: origin.y)
                .transition(reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.96, anchor: .topLeading)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .ignoresSafeArea()
        .animation(
            reduceMotion ? nil : .easeOut(duration: MorphQuoteBarStyle.standard.appearDuration),
            value: active != nil
        )
    }

    /// Places the capsule beside the end of the selection in top-left window coordinates; drops underneath when the
    /// line reaches the right edge, and flips above when near the bottom edge.
    private static func placedOrigin(
        barSize: CGSize,
        anchor: CGRect,
        visible: CGRect,
        containerSize: CGSize
    ) -> CGPoint {
        let margin: CGFloat = 6
        var x = anchor.maxX + 6
        var y = anchor.maxY + 2
        if x + barSize.width > visible.maxX - 4 {
            x = max(visible.minX, min(anchor.maxX, visible.maxX - 4) - barSize.width)
            y = anchor.maxY + 4
        }
        let bottomLimit = min(visible.maxY, containerSize.height) - margin
        if y + barSize.height > bottomLimit {
            y = anchor.minY - barSize.height - 4
        }
        let maxX = max(margin, containerSize.width - barSize.width - margin)
        let maxY = max(margin, containerSize.height - barSize.height - margin)
        return CGPoint(
            x: min(max(x, margin), maxX).rounded(),
            y: min(max(y, margin), maxY).rounded()
        )
    }
}

private struct MorphQuoteOverlayWindowReader: NSViewRepresentable {
    let onWindowNumber: (Int) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onWindowNumber = onWindowNumber
        return view
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {
        nsView.onWindowNumber = onWindowNumber
        if let num = nsView.window?.windowNumber {
            onWindowNumber(num)
        }
    }

    final class ReaderView: NSView {
        var onWindowNumber: ((Int) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let num = window?.windowNumber {
                onWindowNumber?(num)
            }
        }
    }
}

/// Minimal Option-A Liquid Glass capsule bar (`Quote` | `Side Chat`) with subtle SF Symbols, inset capsule
/// hover/press pills, a short centered hairline divider, and keyboard shortcuts in native tooltips.
private struct MorphQuoteBarContentView: View {
    let segments: [CodeQuoteBarSegment]
    let resetSerial: Int
    let onPress: (CodeQuoteBarSegment) -> Void

    private static let style = MorphQuoteBarStyle.standard

    var body: some View {
        let active = segments.isEmpty ? [CodeQuoteBarSegment.quote] : segments
        HStack(spacing: CGFloat(Self.style.segmentGap)) {
            ForEach(Array(active.enumerated()), id: \.element) { index, segment in
                if index > 0 {
                    Capsule()
                        .fill(AnymorphColor.glassDivider)
                        .frame(width: CGFloat(Self.style.dividerWidth), height: CGFloat(Self.style.dividerHeight))
                }
                MorphQuoteBarSegmentButton(
                    segment: segment,
                    resetSerial: resetSerial,
                    action: { onPress(segment) }
                )
            }
        }
        .padding(CGFloat(Self.style.outerInset))
        .frame(height: CGFloat(Self.style.height))
        .fixedSize()
        .morphFloatingGlass(.capsule, in: Capsule(), interactive: true)
    }
}

private struct MorphQuoteBarSegmentButton: View {
    let segment: CodeQuoteBarSegment
    let resetSerial: Int
    let action: () -> Void

    @State private var hovered = false

    private static let style = MorphQuoteBarStyle.standard

    private var title: String {
        switch segment {
        case .quote: L("Quote")
        case .sideChat: L("Side Chat")
        }
    }

    private var accessibilityTitle: String {
        switch segment {
        case .quote: L("Quote Selection")
        case .sideChat: L("Ask in Side Chat")
        }
    }

    private var tooltipText: String {
        let label = segment == .quote ? L("Quote") : L("Ask in Side Chat")
        return MorphQuoteBarStyle.tooltipText(label: label, for: segment)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: CGFloat(Self.style.iconLabelSpacing)) {
                Image(systemName: MorphQuoteBarStyle.symbolName(for: segment))
                    .font(.system(size: CGFloat(Self.style.iconPointSize), weight: .medium))
                    .foregroundStyle(hovered ? AnymorphColor.fgPrimary : AnymorphColor.fgSecondary)
                Text(title)
                    .font(.system(size: CGFloat(Self.style.fontSize), weight: .medium))
                    .foregroundStyle(AnymorphColor.fgPrimary)
                    .lineLimit(1)
            }
            .padding(.horizontal, CGFloat(Self.style.segmentHorizontalPadding))
            .frame(height: CGFloat(Self.style.height - Self.style.outerInset * 2))
            .contentShape(Capsule())
        }
        .buttonStyle(MorphQuoteBarPillButtonStyle(isHovered: hovered))
        .onHover { hovered = $0 }
        .onChange(of: resetSerial) { _, _ in hovered = false }
        .help(tooltipText)
        .accessibilityLabel(accessibilityTitle)
    }
}

private struct MorphQuoteBarPillButtonStyle: ButtonStyle {
    let isHovered: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                Capsule()
                    .fill(
                        configuration.isPressed
                            ? AnymorphColor.glassPillPressed
                            : (isHovered ? AnymorphColor.glassPillHover : Color.clear)
                    )
            )
            .scaleEffect(configuration.isPressed ? 0.965 : 1)
            .animation(AnymorphMotion.instant, value: configuration.isPressed)
            .animation(AnymorphMotion.fast, value: isHovered)
            .morphPointerCursor()
    }
}

// MARK: Shared Live-Scroll & Viewport Tile Coordinator

/// Shared per-`NSScrollView` live-scroll tracker and viewport tile coordinator.
/// Holds ONE set of `NotificationCenter` observers per `NSScrollView` (with a weak `NSHashTable` of
/// `MorphMarkdownHostView`s — zero per-host observers!), coordinates viewport-culled tile rasterization and
/// idle offscreen backing-store eviction, and exposes `isLiveScrolling(in:)` / `isAnyConversationLiveScrolling`
/// so hover handlers suppress mid-scroll cursor/re-render storms.
@MainActor
public final class MorphMacLiveScrollCoordinator {
    public static let shared = MorphMacLiveScrollCoordinator()

    @MainActor
    private final class ScrollEntry {
        let id: ObjectIdentifier
        weak var scrollView: NSScrollView?
        weak var clipView: NSClipView?
        weak var observedDocumentView: NSView?
        weak var observedWindow: NSWindow?
        var isLiveScrolling = false
        var explicitlyObserved = false
        var lastVisibleRect: CGRect = .null
        var pendingDocumentFrameSync = false
        let hosts = NSHashTable<MorphMarkdownHostView>.weakObjects()
        var willStartObserver: NSObjectProtocol?
        var didLiveScrollObserver: NSObjectProtocol?
        var didEndObserver: NSObjectProtocol?
        var boundsChangedObserver: NSObjectProtocol?
        var documentFrameObserver: NSObjectProtocol?
        var windowEndLiveResizeObserver: NSObjectProtocol?
        var idleEvictWorkItem: DispatchWorkItem?

        init(id: ObjectIdentifier, scrollView: NSScrollView) {
            self.id = id
            self.scrollView = scrollView
            self.clipView = scrollView.contentView
        }

        func tearDown() {
            idleEvictWorkItem?.cancel()
            idleEvictWorkItem = nil
            let center = NotificationCenter.default
            if let obs = willStartObserver { center.removeObserver(obs) }
            if let obs = didLiveScrollObserver { center.removeObserver(obs) }
            if let obs = didEndObserver { center.removeObserver(obs) }
            if let obs = boundsChangedObserver { center.removeObserver(obs) }
            if let obs = documentFrameObserver { center.removeObserver(obs) }
            if let obs = windowEndLiveResizeObserver { center.removeObserver(obs) }
            willStartObserver = nil
            didLiveScrollObserver = nil
            didEndObserver = nil
            boundsChangedObserver = nil
            documentFrameObserver = nil
            windowEndLiveResizeObserver = nil
            observedDocumentView = nil
            observedWindow = nil
        }
    }

    private var entries: [ObjectIdentifier: ScrollEntry] = [:]
    private var activeLiveScrollIDs: Set<ObjectIdentifier> = []

    private init() {}

    /// Returns `true` while `scrollView` is actively in a live trackpad/momentum scroll gesture.
    public static func isLiveScrolling(in scrollView: NSScrollView?) -> Bool {
        guard let scrollView else { return false }
        return shared.entries[ObjectIdentifier(scrollView)]?.isLiveScrolling == true
    }

    /// Returns `true` when any observed conversation `NSScrollView` is actively live-scrolling.
    public static var isAnyConversationLiveScrolling: Bool {
        let coordinator = shared
        guard !coordinator.activeLiveScrollIDs.isEmpty else { return false }
        var hasAlive = false
        var stale: [ObjectIdentifier] = []
        for id in coordinator.activeLiveScrollIDs {
            if let entry = coordinator.entries[id], entry.scrollView != nil, entry.isLiveScrolling {
                hasAlive = true
            } else {
                stale.append(id)
            }
        }
        for id in stale {
            coordinator.activeLiveScrollIDs.remove(id)
        }
        return hasAlive
    }

    /// Ensures `scrollView` is observed for live-scroll state even before any markdown host attaches.
    public static func observe(scrollView: NSScrollView) {
        let entry = shared.ensureEntry(for: scrollView)
        entry.explicitlyObserved = true
    }

    func registerHost(_ host: MorphMarkdownHostView, in scrollView: NSScrollView) -> ObjectIdentifier {
        let entry = ensureEntry(for: scrollView)
        entry.hosts.add(host)
        attachAuxiliaryObservers(for: entry, scrollView: scrollView)
        return entry.id
    }

    func unregisterHost(_ host: MorphMarkdownHostView, fromScrollViewID id: ObjectIdentifier) {
        guard let entry = entries[id] else { return }
        entry.hosts.remove(host)
        if entry.scrollView == nil || (!entry.explicitlyObserved && entry.hosts.allObjects.isEmpty) {
            removeEntry(id: id)
        }
    }

    private func pruneDeadEntries() {
        var dead: [ObjectIdentifier] = []
        for (id, entry) in entries where entry.scrollView == nil {
            dead.append(id)
        }
        for id in dead {
            removeEntry(id: id)
        }
    }

    private func ensureEntry(for scrollView: NSScrollView) -> ScrollEntry {
        pruneDeadEntries()
        let id = ObjectIdentifier(scrollView)
        if let existing = entries[id] {
            attachAuxiliaryObservers(for: existing, scrollView: scrollView)
            return existing
        }
        let entry = ScrollEntry(id: id, scrollView: scrollView)
        let center = NotificationCenter.default
        let clipView = scrollView.contentView
        clipView.postsBoundsChangedNotifications = true

        entry.willStartObserver = center.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWillStartLiveScroll(id: id)
            }
        }
        entry.didLiveScrollObserver = center.addObserver(
            forName: NSScrollView.didLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleViewportUpdate(id: id, force: false)
            }
        }
        entry.didEndObserver = center.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleDidEndLiveScroll(id: id)
            }
        }
        entry.boundsChangedObserver = center.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleBoundsDidChange(id: id)
            }
        }

        entries[id] = entry
        attachAuxiliaryObservers(for: entry, scrollView: scrollView)
        return entry
    }

    private func attachAuxiliaryObservers(for entry: ScrollEntry, scrollView: NSScrollView) {
        let center = NotificationCenter.default
        if let docView = scrollView.documentView, entry.observedDocumentView !== docView {
            if let oldObs = entry.documentFrameObserver {
                center.removeObserver(oldObs)
                entry.documentFrameObserver = nil
            }
            docView.postsFrameChangedNotifications = true
            entry.observedDocumentView = docView
            let id = entry.id
            entry.documentFrameObserver = center.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: docView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleDocumentFrameSync(id: id)
                }
            }
        }
        if let window = scrollView.window, entry.observedWindow !== window {
            if let oldObs = entry.windowEndLiveResizeObserver {
                center.removeObserver(oldObs)
                entry.windowEndLiveResizeObserver = nil
            }
            entry.observedWindow = window
            let id = entry.id
            entry.windowEndLiveResizeObserver = center.addObserver(
                forName: NSWindow.didEndLiveResizeNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleDidEndLiveResize(id: id)
                }
            }
        }
    }

    private func removeEntry(id: ObjectIdentifier) {
        activeLiveScrollIDs.remove(id)
        if let entry = entries.removeValue(forKey: id) {
            entry.tearDown()
        }
    }

    private func handleWillStartLiveScroll(id: ObjectIdentifier) {
        guard let entry = entries[id], entry.scrollView != nil else {
            removeEntry(id: id)
            return
        }
        entry.isLiveScrolling = true
        activeLiveScrollIDs.insert(id)
        entry.idleEvictWorkItem?.cancel()
        entry.idleEvictWorkItem = nil

        for host in entry.hosts.allObjects {
            host.deactivateSelectionlessTextViewForLiveScroll()
        }
    }

    private func handleBoundsDidChange(id: ObjectIdentifier) {
        guard let entry = entries[id] else { return }
        handleViewportUpdate(id: id, force: false)
        if !entry.isLiveScrolling {
            scheduleIdleEviction(id: id, delay: 0.4)
        }
    }

    private func handleDidEndLiveScroll(id: ObjectIdentifier) {
        guard let entry = entries[id] else {
            activeLiveScrollIDs.remove(id)
            return
        }
        entry.isLiveScrolling = false
        activeLiveScrollIDs.remove(id)
        handleViewportUpdate(id: id, force: true)
        scheduleIdleEviction(id: id, delay: 0.25)
    }

    private func handleDidEndLiveResize(id: ObjectIdentifier) {
        handleViewportUpdate(id: id, force: true)
        scheduleIdleEviction(id: id, delay: 0.25)
    }

    private func scheduleDocumentFrameSync(id: ObjectIdentifier) {
        guard let entry = entries[id], !entry.pendingDocumentFrameSync else { return }
        entry.pendingDocumentFrameSync = true
        DispatchQueue.main.async { [weak self] in
            guard let self, let entry = self.entries[id] else { return }
            entry.pendingDocumentFrameSync = false
            self.handleViewportUpdate(id: id, force: true)
        }
    }

    private func handleViewportUpdate(id: ObjectIdentifier, force: Bool) {
        guard let entry = entries[id],
              let scrollView = entry.scrollView,
              let clipView = entry.clipView else {
            removeEntry(id: id)
            return
        }
        let clipBounds = clipView.bounds
        guard !clipBounds.isEmpty else { return }
        let docVisible = clipView.documentVisibleRect
        if !force, docVisible == entry.lastVisibleRect {
            return
        }
        entry.lastVisibleRect = docVisible

        let inLiveResize = scrollView.window?.inLiveResize == true
        let margin: CGFloat = inLiveResize ? 200 : max(600, clipBounds.height * 1.25)
        let prefetchBandInClip = clipBounds.insetBy(dx: 0, dy: -margin)

        let allHosts = entry.hosts.allObjects
        if allHosts.isEmpty {
            if !entry.explicitlyObserved {
                removeEntry(id: id)
            }
            return
        }
        for host in allHosts where host.hasAnyUnrasterizedTile {
            host.rasterizeTiles(inPrefetchBandInClip: prefetchBandInClip, clipView: clipView)
        }
    }

    private func scheduleIdleEviction(id: ObjectIdentifier, delay: TimeInterval) {
        guard let entry = entries[id] else { return }
        entry.idleEvictWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.performIdleEviction(id: id)
            }
        }
        entry.idleEvictWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func performIdleEviction(id: ObjectIdentifier) {
        guard let entry = entries[id],
              !entry.isLiveScrolling,
              let scrollView = entry.scrollView,
              let clipView = entry.clipView else { return }
        entry.idleEvictWorkItem = nil
        if scrollView.window?.inLiveResize == true {
            return
        }
        let clipBounds = clipView.bounds
        guard !clipBounds.isEmpty else { return }
        let evictMargin = max(1200, clipBounds.height * 2.5)
        let evictBandInClip = clipBounds.insetBy(dx: 0, dy: -evictMargin)

        let allHosts = entry.hosts.allObjects
        if allHosts.isEmpty {
            if !entry.explicitlyObserved {
                removeEntry(id: id)
            }
            return
        }
        for host in allHosts where host.hasAnyRasterizedTile {
            host.evictTiles(outsideEvictBandInClip: evictBandInClip, clipView: clipView)
        }
    }
}

public typealias MorphLiveScrollState = MorphMacLiveScrollCoordinator

// MARK: Static tile host + on-demand NSTextView

/// Fixed view-local raster tile for idle prose rendering. Plain `CALayer` backing stores stay untouched by AppKit's
/// `NSViewBackingLayerContents` visible-rect tiling, so fractional trackpad scroll offsets never force re-rasterization.
private final class MorphMarkdownTileLayer: CALayer {
    nonisolated(unsafe) weak var owner: MorphMarkdownHostView?
    nonisolated(unsafe) var verticalOffset: CGFloat = 0
    nonisolated(unsafe) var needsRasterize: Bool = true

    override func draw(in ctx: CGContext) {
        let owner = self.owner
        let offset = self.verticalOffset
        let tileBounds = self.bounds
        nonisolated(unsafe) let unsafeTile = self
        nonisolated(unsafe) let unsafeCtx = ctx
        MainActor.assumeIsolated {
            owner?.drawTile(unsafeTile, in: unsafeCtx, verticalOffset: offset, tileBounds: tileBounds)
        }
    }

    override func action(forKey event: String) -> (any CAAction)? {
        NSNull()
    }
}

/// Hosts a TextKit 1 layout stack rendered into static view-local `CALayer` tiles while idle/scrolling, and swaps in a
/// live `MorphMarkdownNSTextView` sharing the exact same `NSTextContainer` on pointer press or context menu.
final class MorphMarkdownHostView: NSView {
    private static let maxTileHeight: CGFloat = 1024

    let textStorage = NSTextStorage()
    let layoutManager = MorphMarkdownLayoutManager()
    let textContainer = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))

    private(set) var content: MorphSelectableMarkdownContent?
    private(set) var activeTextView: MorphMarkdownNSTextView?
    weak var textViewDelegate: (any NSTextViewDelegate)?
    var quoteAction: MorphQuoteSelectionAction? {
        didSet {
            activeTextView?.quoteAction = quoteAction
        }
    }
    var quoteSource: MorphQuoteSource? {
        didSet {
            activeTextView?.quoteSource = quoteSource
        }
    }
    var segmentId: Int? {
        didSet {
            activeTextView?.segmentId = segmentId
        }
    }
    var askInSideChat: MorphAskInSideChatAction? {
        didSet {
            activeTextView?.askInSideChat = askInSideChat
        }
    }
    var openLinkInMorph: MorphOpenLinkInMorphAction? {
        didSet {
            activeTextView?.openLinkInMorph = openLinkInMorph
        }
    }

    private var tileLayers: [MorphMarkdownTileLayer] = []
    private var tilesNeedRefresh = true
    private var lastTiledSize: CGSize = .zero
    private var lastBackingScale: CGFloat = 0
    private(set) var hasAnyUnrasterizedTile = true
    private(set) var hasAnyRasterizedTile = false
    private weak var registeredScrollView: NSScrollView?
    private var registeredScrollViewID: ObjectIdentifier?
    private var scheduledDeferredViewportCheck = false
    private var hoverTrackingArea: NSTrackingArea?
    private var cursorPolicy = MacOverlayCursorPolicy()
    private var cachedLinkRects: [CGRect]?
    private var cachedLinkRectsWidth: CGFloat = -1
    private var cachedLinkRectsScale: CGFloat = -1

    private var appliedFindHighlights: [CodeFindRange] = []
    private var lastFocusedFindToken = 0
    private var pendingFindFocus: (range: NSRange, token: Int, alwaysCenter: Bool)?
    private var lastHandledQuoteJumpSeq = 0
    private var pendingQuoteJump: (range: NSRange, seq: Int)?
    private static var expiredQuoteJumpSeqs: Set<Int> = []
    private var lastHandledHeadingScrollSeq = 0
    private var pendingHeadingScroll: (range: NSRange, seq: Int, topInset: CGFloat)?

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        textStorage.addLayoutManager(layoutManager)
        textContainer.widthTracksTextView = false
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)

        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: Content & Find

    func setContent(_ newContent: MorphSelectableMarkdownContent) {
        guard newContent !== content else { return }
        content = newContent
        layoutManager.hasQuotes = newContent.hasQuotes
        cachedLinkRects = nil
        cachedLinkRectsWidth = -1
        cachedLinkRectsScale = -1
        textStorage.setAttributedString(newContent.attributed)
        activeTextView?.syncContentReference(newContent)
        if !appliedFindHighlights.isEmpty {
            applyFindHighlightsToLayoutManager(appliedFindHighlights)
        }
        invalidateTiles()
        activeTextView?.needsDisplay = true
    }

    func setFindHighlights(_ ranges: [CodeFindRange], focusToken: Int, alwaysCenter: Bool) {
        if ranges != appliedFindHighlights {
            appliedFindHighlights = ranges
            applyFindHighlightsToLayoutManager(ranges)
            invalidateTiles()
            activeTextView?.needsDisplay = true
        }
        if focusToken > 0, focusToken != lastFocusedFindToken,
           let active = ranges.first(where: \.isActive),
           let clamped = clampedNSRange(active.range) {
            pendingFindFocus = (clamped, focusToken, alwaysCenter)
            flushPendingFindFocusIfReady()
        } else if focusToken == 0 {
            pendingFindFocus = nil
        }
    }

    func setQuoteJumpSelection(range: Range<Int>?, seq: Int) {
        if seq > 0, seq != lastHandledQuoteJumpSeq, !Self.expiredQuoteJumpSeqs.contains(seq),
           let range,
           let clamped = clampedNSRange(range) {
            pendingQuoteJump = (clamped, seq)
            flushPendingQuoteJumpIfReady()
        } else if seq == 0 {
            pendingQuoteJump = nil
        }
    }

    func setHeadingScrollTarget(blockId: Int?, seq: Int, topInset: CGFloat) {
        if seq > 0, seq != lastHandledHeadingScrollSeq,
           let blockId,
           let rawRange = content?.headingRangesByBlockId[blockId],
           rawRange.location < textStorage.length {
            let safeLen = min(rawRange.length, textStorage.length - rawRange.location)
            if safeLen > 0 {
                pendingHeadingScroll = (NSRange(location: rawRange.location, length: safeLen), seq, topInset)
                flushPendingHeadingScrollIfReady()
                return
            }
        }
        if seq == 0 {
            pendingHeadingScroll = nil
        }
    }

    private func applyFindHighlightsToLayoutManager(_ ranges: [CodeFindRange]) {
        layoutManager.findHighlights = ranges
        let whole = NSRange(location: 0, length: textStorage.length)
        if whole.length > 0 {
            layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: whole)
            for item in ranges where item.isActive {
                if let clamped = clampedNSRange(item.range) {
                    layoutManager.addTemporaryAttributes(
                        [.foregroundColor: MorphMarkdownInk.findActiveInk],
                        forCharacterRange: clamped
                    )
                }
            }
        }
    }

    private func clampedNSRange(_ range: Range<Int>) -> NSRange? {
        let length = textStorage.length
        guard length > 0 else { return nil }
        let lower = max(0, min(range.lowerBound, length))
        let upper = max(lower, min(range.upperBound, length))
        guard lower < upper else { return nil }
        return NSRange(location: lower, length: upper - lower)
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        syncScrollRegistration()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncScrollRegistration()
        if window != nil {
            let scale = resolvedBackingScale()
            if abs(scale - lastBackingScale) > 0.01 {
                lastBackingScale = scale
                for tile in tileLayers {
                    tile.contentsScale = scale
                }
                invalidateTiles()
            } else {
                rasterizeVisibleTilesIfNeeded()
            }
            flushPendingFindFocusIfReady()
            flushPendingQuoteJumpIfReady()
            flushPendingHeadingScrollIfReady()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            unregisterFromScrollCoordinator()
            cursorPolicy.resetOwnership()
            deactivateTextView()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    private func enclosingVerticalScrollView() -> NSScrollView? {
        var current = enclosingScrollView
        while let sv = current {
            if !sv.hasVerticalScroller, sv.verticalScrollElasticity == .none, let parent = sv.enclosingScrollView {
                current = parent
                continue
            }
            return sv
        }
        return nil
    }

    private func syncScrollRegistration() {
        guard window != nil else {
            unregisterFromScrollCoordinator()
            return
        }
        let target = enclosingVerticalScrollView()
        if target === registeredScrollView {
            if let target {
                _ = MorphMacLiveScrollCoordinator.shared.registerHost(self, in: target)
            }
            return
        }
        unregisterFromScrollCoordinator()
        if let target {
            registeredScrollView = target
            registeredScrollViewID = MorphMacLiveScrollCoordinator.shared.registerHost(self, in: target)
        }
    }

    private func unregisterFromScrollCoordinator() {
        if let id = registeredScrollViewID {
            MorphMacLiveScrollCoordinator.shared.unregisterHost(self, fromScrollViewID: id)
            registeredScrollViewID = nil
        }
        registeredScrollView = nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        invalidateTiles()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = resolvedBackingScale()
        if abs(scale - lastBackingScale) > 0.01 {
            lastBackingScale = scale
            for tile in tileLayers {
                tile.contentsScale = scale
            }
            invalidateTiles()
        }
    }

    private func resolvedBackingScale() -> CGFloat {
        max(1, window?.backingScaleFactor ?? layoutManager.pixelScale)
    }

    private func flushPendingFindFocusIfReady() {
        guard window != nil, let pending = pendingFindFocus, pending.token != lastFocusedFindToken else { return }
        let targetToken = pending.token
        let targetRange = pending.range
        let alwaysCenter = pending.alwaysCenter
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.window != nil,
                  self.pendingFindFocus?.token == targetToken,
                  self.lastFocusedFindToken != targetToken,
                  targetRange.location < self.textStorage.length else { return }
            self.lastFocusedFindToken = targetToken
            self.pendingFindFocus = nil

            let safeLength = min(targetRange.length, self.textStorage.length - targetRange.location)
            guard safeLength > 0 else { return }
            let safeRange = NSRange(location: targetRange.location, length: safeLength)
            if abs(self.textContainer.size.width - self.bounds.width) > 0.01, self.bounds.width > 0 {
                self.textContainer.size = NSSize(width: self.bounds.width, height: .greatestFiniteMagnitude)
            }
            self.layoutManager.ensureLayout(for: self.textContainer)
            let glyphs = self.layoutManager.glyphRange(forCharacterRange: safeRange, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return }
            var rect = self.layoutManager.boundingRect(forGlyphRange: glyphs, in: self.textContainer)
            let used = self.layoutManager.lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            if rect.height < used.height {
                rect.origin.y = min(rect.origin.y, used.minY)
                rect.size.height = max(rect.size.height, used.height)
            }
            MorphAppKitScroll.scrollRectToVisibleCenter(rect, in: self, alwaysCenter: alwaysCenter)
        }
    }

    private func flushPendingQuoteJumpIfReady() {
        guard window != nil, bounds.width > 0,
              let pending = pendingQuoteJump,
              pending.seq != lastHandledQuoteJumpSeq else { return }
        let targetSeq = pending.seq
        let targetRange = pending.range
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.window != nil,
                  self.bounds.width > 0,
                  self.pendingQuoteJump?.seq == targetSeq,
                  self.lastHandledQuoteJumpSeq != targetSeq,
                  targetRange.location < self.textStorage.length else { return }
            self.lastHandledQuoteJumpSeq = targetSeq
            self.pendingQuoteJump = nil

            let safeLength = min(targetRange.length, self.textStorage.length - targetRange.location)
            guard safeLength > 0 else { return }
            let safeRange = NSRange(location: targetRange.location, length: safeLength)
            if abs(self.textContainer.size.width - self.bounds.width) > 0.01 {
                self.textContainer.size = NSSize(width: self.bounds.width, height: .greatestFiniteMagnitude)
            }
            self.layoutManager.ensureLayout(for: self.textContainer)
            let glyphs = self.layoutManager.glyphRange(forCharacterRange: safeRange, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return }
            var rect = self.layoutManager.boundingRect(forGlyphRange: glyphs, in: self.textContainer)
            let used = self.layoutManager.lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            if rect.height < used.height {
                rect.origin.y = min(rect.origin.y, used.minY)
                rect.size.height = max(rect.size.height, used.height)
            }
            MorphAppKitScroll.scrollRectToVisibleCenter(
                rect,
                in: self,
                alwaysCenter: false,
                preferTopForTallRect: true
            )
            let tv = self.activateTextView()
            self.window?.makeFirstResponder(tv)
            tv.selectQuotedPassage(safeRange)
            DispatchQueue.main.async {
                Self.expiredQuoteJumpSeqs.insert(targetSeq)
                if Self.expiredQuoteJumpSeqs.count > 64 {
                    Self.expiredQuoteJumpSeqs.removeAll(keepingCapacity: true)
                    Self.expiredQuoteJumpSeqs.insert(targetSeq)
                }
            }
        }
    }

    private func flushPendingHeadingScrollIfReady() {
        guard window != nil, bounds.width > 0,
              let pending = pendingHeadingScroll,
              pending.seq != lastHandledHeadingScrollSeq else { return }
        let targetSeq = pending.seq
        let targetRange = pending.range
        let topInset = pending.topInset
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.window != nil,
                  self.bounds.width > 0,
                  self.pendingHeadingScroll?.seq == targetSeq,
                  self.lastHandledHeadingScrollSeq != targetSeq,
                  targetRange.location < self.textStorage.length else { return }
            self.lastHandledHeadingScrollSeq = targetSeq
            self.pendingHeadingScroll = nil

            let safeLength = min(targetRange.length, self.textStorage.length - targetRange.location)
            guard safeLength > 0 else { return }
            let safeRange = NSRange(location: targetRange.location, length: safeLength)
            if abs(self.textContainer.size.width - self.bounds.width) > 0.01 {
                self.textContainer.size = NSSize(width: self.bounds.width, height: .greatestFiniteMagnitude)
            }
            self.layoutManager.ensureLayout(for: self.textContainer)
            let glyphs = self.layoutManager.glyphRange(forCharacterRange: safeRange, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return }
            var rect = self.layoutManager.boundingRect(forGlyphRange: glyphs, in: self.textContainer)
            let used = self.layoutManager.lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            if rect.height < used.height {
                rect.origin.y = min(rect.origin.y, used.minY)
                rect.size.height = max(rect.size.height, used.height)
            }
            MorphAppKitScroll.scrollRectToTop(rect, in: self, topClearance: topInset + 18)
        }
    }

    // MARK: Sizing & Tile Management

    func fittingSize(width: CGFloat, displayScale: CGFloat) -> CGSize {
        let scale = max(1, displayScale)
        let width = (width * scale).rounded() / scale
        let key = MorphSelectableMarkdownContent.SizeKey(width: width, scale: scale)
        // Even a cached size needs the grid set here, or this view would draw on another grid than it was sized on.
        layoutManager.pixelScale = scale
        if let size = content?.cachedSize(for: key) {
            return size
        }
        let isUnbounded = width >= 99_000
        if isUnbounded {
            let source = content?.attributed ?? textStorage
            let size = MorphMarkdownUnboundedMeasurer.shared.measure(
                attributed: source,
                hasQuotes: content?.hasQuotes ?? layoutManager.hasQuotes,
                width: width,
                displayScale: scale
            )
            if window?.inLiveResize != true {
                content?.storeSize(size, for: key)
            }
            return size
        }
        if textContainer.size.width != width {
            textContainer.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        }
        layoutManager.ensureLayout(for: textContainer)
        var maxY: CGFloat = 0
        let totalGlyphs = layoutManager.numberOfGlyphs
        if totalGlyphs > 0 {
            maxY = layoutManager.lineFragmentUsedRect(forGlyphAt: totalGlyphs - 1, effectiveRange: nil, withoutAdditionalLayout: true).maxY
        }
        if layoutManager.extraLineFragmentTextContainer != nil {
            maxY = max(maxY, layoutManager.extraLineFragmentRect.maxY)
        }
        let size = CGSize(
            width: (width * scale).rounded(.up) / scale,
            height: (maxY * scale - 0.001).rounded(.up) / scale
        )
        if window?.inLiveResize != true {
            content?.storeSize(size, for: key)
        }
        return size
    }

    override func layout() {
        super.layout()
        syncGeometryAndTiles()
        flushPendingQuoteJumpIfReady()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncGeometryAndTiles()
        flushPendingQuoteJumpIfReady()
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        let moved = abs(newOrigin.x - frame.origin.x) > 0.5 || abs(newOrigin.y - frame.origin.y) > 0.5
        super.setFrameOrigin(newOrigin)
        if moved, window != nil, hasAnyUnrasterizedTile {
            if registeredScrollView == nil {
                syncScrollRegistration()
            }
            rasterizeVisibleTilesIfNeeded()
        }
    }

    private func invalidateTiles() {
        tilesNeedRefresh = true
        hasAnyUnrasterizedTile = !tileLayers.isEmpty
        guard activeTextView == nil else {
            for tile in tileLayers {
                tile.needsRasterize = true
            }
            return
        }
        if tileLayers.isEmpty {
            syncGeometryAndTiles()
            return
        }
        tilesNeedRefresh = false
        let visibleBandInHost = activePrefetchBandInHost()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var anyRasterized = false
        for tile in tileLayers {
            tile.needsRasterize = true
            if let band = visibleBandInHost {
                if !band.isNull && tile.frame.intersects(band) {
                    tile.setNeedsDisplay()
                    anyRasterized = true
                } else if tile.contents != nil {
                    tile.contents = nil
                }
            } else {
                // Not attached to a scroll view (e.g., popover/dialog): rasterize immediately.
                tile.setNeedsDisplay()
                anyRasterized = true
            }
        }
        CATransaction.commit()
        hasAnyRasterizedTile = anyRasterized
        hasAnyUnrasterizedTile = !tileLayers.isEmpty
    }

    private func setTilesHidden(_ hidden: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for tile in tileLayers {
            tile.isHidden = hidden
        }
        CATransaction.commit()
        if !hidden {
            if tilesNeedRefresh {
                syncGeometryAndTiles()
            } else {
                rasterizeVisibleTilesIfNeeded()
            }
        }
    }

    /// Returns the prefetch band in `self` coordinates when inside a scroll view:
    /// - `nil`: no enclosing vertical `NSScrollView` -> rasterize all tiles unconditionally.
    /// - `.null`: enclosing `NSScrollView` exists, but its clipView hasn't laid out yet -> defer rasterization.
    /// - non-null `CGRect`: rasterize only tiles intersecting this rect.
    private func activePrefetchBandInHost() -> CGRect? {
        guard window != nil else {
            return .null
        }
        guard let scrollView = registeredScrollView ?? enclosingVerticalScrollView() else {
            return nil
        }
        let clipView = scrollView.contentView
        let clipBounds = clipView.bounds
        guard !clipBounds.isEmpty else {
            scheduleDeferredViewportCheckIfNeeded()
            return .null
        }
        let inLiveResize = window?.inLiveResize == true
        let margin: CGFloat = inLiveResize ? 200 : max(600, clipBounds.height * 1.25)
        let prefetchBandInClip = clipBounds.insetBy(dx: 0, dy: -margin)
        let hostFrameInClip = clipView.convert(bounds, from: self)
        guard hostFrameInClip.intersects(prefetchBandInClip) else {
            return .zero
        }
        return convert(prefetchBandInClip, from: clipView)
    }

    private func scheduleDeferredViewportCheckIfNeeded() {
        guard window != nil, !scheduledDeferredViewportCheck else { return }
        scheduledDeferredViewportCheck = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduledDeferredViewportCheck = false
            self.syncScrollRegistration()
            self.rasterizeVisibleTilesIfNeeded()
        }
    }

    private func syncGeometryAndTiles() {
        let size = bounds.size
        if let tv = activeTextView, tv.frame != bounds {
            tv.frame = bounds
        }
        guard size.width > 0, size.height > 0 else {
            if !tileLayers.isEmpty {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                for tile in tileLayers { tile.removeFromSuperlayer() }
                tileLayers.removeAll()
                CATransaction.commit()
                lastTiledSize = .zero
                hasAnyUnrasterizedTile = false
                hasAnyRasterizedTile = false
            }
            return
        }

        if window != nil && registeredScrollView == nil {
            syncScrollRegistration()
        }

        let sizeChanged = abs(size.width - lastTiledSize.width) > 0.01 || abs(size.height - lastTiledSize.height) > 0.01
        guard sizeChanged || tilesNeedRefresh || tileLayers.isEmpty else { return }
        if activeTextView == nil, abs(textContainer.size.width - size.width) > 0.01 {
            textContainer.size = NSSize(width: size.width, height: .greatestFiniteMagnitude)
        }
        guard let rootLayer = layer else { return }

        let scale = resolvedBackingScale()
        lastBackingScale = scale
        let tileHeight = Self.maxTileHeight
        let neededCount = max(1, Int(ceil(size.height / tileHeight)))
        let hideTiles = activeTextView != nil
        let visibleBandInHost = hideTiles ? nil : activePrefetchBandInHost()

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        while tileLayers.count > neededCount {
            tileLayers.removeLast().removeFromSuperlayer()
        }
        while tileLayers.count < neededCount {
            let tile = MorphMarkdownTileLayer()
            tile.owner = self
            tile.isOpaque = false
            tile.drawsAsynchronously = false
            tile.contentsScale = scale
            tile.isHidden = hideTiles
            tile.needsRasterize = true
            rootLayer.insertSublayer(tile, at: UInt32(tileLayers.count))
            tileLayers.append(tile)
        }

        var anyUnrasterized = false
        var anyRasterized = false
        for index in 0..<neededCount {
            let tile = tileLayers[index]
            let y = CGFloat(index) * tileHeight
            let h = min(tileHeight, size.height - y)
            let frame = CGRect(x: 0, y: y, width: size.width, height: h)
            let frameChanged = tile.frame != frame || abs(tile.verticalOffset - y) > 0.01
            let scaleChanged = abs(tile.contentsScale - scale) > 0.01
            if frameChanged {
                tile.frame = frame
                tile.verticalOffset = y
            }
            if scaleChanged {
                tile.contentsScale = scale
            }
            tile.isHidden = hideTiles

            if frameChanged || scaleChanged || tilesNeedRefresh {
                tile.needsRasterize = true
            }

            if hideTiles {
                if frameChanged || scaleChanged {
                    tilesNeedRefresh = true
                }
                if tile.needsRasterize { anyUnrasterized = true }
                if tile.contents != nil { anyRasterized = true }
            } else if tile.needsRasterize {
                let shouldRasterizeNow: Bool
                if let band = visibleBandInHost {
                    shouldRasterizeNow = !band.isNull && !band.isEmpty && tile.frame.intersects(band)
                } else {
                    shouldRasterizeNow = true
                }
                if shouldRasterizeNow {
                    if !tile.needsDisplay() {
                        tile.setNeedsDisplay()
                    }
                    anyRasterized = true
                } else if frameChanged || scaleChanged || tilesNeedRefresh {
                    // Release stale bitmap for offscreen tiles whose geometry/content changed.
                    if tile.contents != nil {
                        tile.contents = nil
                    }
                }
                anyUnrasterized = true
            } else if tile.contents != nil {
                anyRasterized = true
            }
        }

        CATransaction.commit()
        lastTiledSize = size
        hasAnyUnrasterizedTile = anyUnrasterized
        hasAnyRasterizedTile = anyRasterized
        if !hideTiles {
            tilesNeedRefresh = false
        }
    }

    private func rasterizeVisibleTilesIfNeeded() {
        guard activeTextView == nil, !tileLayers.isEmpty, hasAnyUnrasterizedTile else { return }
        let visibleBandInHost = activePrefetchBandInHost()
        if let band = visibleBandInHost, band.isNull || band.isEmpty {
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var anyRequested = false
        for tile in tileLayers where tile.needsRasterize {
            let intersects = visibleBandInHost.map { tile.frame.intersects($0) } ?? true
            if intersects {
                if !tile.needsDisplay() {
                    tile.setNeedsDisplay()
                }
                anyRequested = true
            }
        }
        CATransaction.commit()
        if anyRequested {
            hasAnyRasterizedTile = true
        }
    }

    fileprivate func rasterizeTiles(inPrefetchBandInClip prefetchBandInClip: CGRect, clipView: NSClipView) {
        guard activeTextView == nil, !tileLayers.isEmpty, hasAnyUnrasterizedTile else { return }
        let hostFrameInClip = clipView.convert(bounds, from: self)
        guard hostFrameInClip.intersects(prefetchBandInClip) else { return }
        let bandInHost = convert(prefetchBandInClip, from: clipView)
        var anyRequested = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for tile in tileLayers where tile.needsRasterize {
            if tile.frame.intersects(bandInHost) {
                if !tile.needsDisplay() {
                    tile.setNeedsDisplay()
                }
                anyRequested = true
            }
        }
        CATransaction.commit()
        if anyRequested {
            hasAnyRasterizedTile = true
        }
    }

    fileprivate func evictTiles(outsideEvictBandInClip evictBandInClip: CGRect, clipView: NSClipView) {
        guard activeTextView == nil, !tileLayers.isEmpty, hasAnyRasterizedTile else { return }
        let hostFrameInClip = clipView.convert(bounds, from: self)
        if !hostFrameInClip.intersects(evictBandInClip) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for tile in tileLayers {
                if tile.contents != nil {
                    tile.contents = nil
                }
                tile.needsRasterize = true
            }
            CATransaction.commit()
            hasAnyRasterizedTile = false
            hasAnyUnrasterizedTile = true
            return
        }
        // Tall hosts straddling the viewport: evict only individual tiles outside the 2.5× evict band.
        guard tileLayers.count > 1 else { return }
        let evictBandInHost = convert(evictBandInClip, from: clipView)
        var anyRemainingRasterized = false
        var anyEvicted = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for tile in tileLayers {
            if !tile.frame.intersects(evictBandInHost) {
                if tile.contents != nil || !tile.needsRasterize {
                    tile.contents = nil
                    tile.needsRasterize = true
                    anyEvicted = true
                }
            } else if tile.contents != nil || !tile.needsRasterize {
                anyRemainingRasterized = true
            }
        }
        CATransaction.commit()
        if anyEvicted {
            hasAnyUnrasterizedTile = true
        }
        hasAnyRasterizedTile = anyRemainingRasterized
    }

    fileprivate func drawTile(_ tile: MorphMarkdownTileLayer, in ctx: CGContext, verticalOffset: CGFloat, tileBounds: CGRect) {
        guard textStorage.length > 0, bounds.width > 0, tileBounds.height > 0 else { return }
        if abs(textContainer.size.width - bounds.width) > 0.01 {
            textContainer.size = NSSize(width: bounds.width, height: .greatestFiniteMagnitude)
        }
        layoutManager.ensureLayout(for: textContainer)
        guard layoutManager.numberOfGlyphs > 0 else { return }

        let queryRect = CGRect(
            x: 0,
            y: max(0, verticalOffset - 8),
            width: max(1, bounds.width),
            height: tileBounds.height + 16
        )
        let glyphRange = layoutManager.glyphRange(forBoundingRectWithoutAdditionalLayout: queryRect, in: textContainer)
        tile.needsRasterize = false
        hasAnyRasterizedTile = true
        if !tileLayers.contains(where: \.needsRasterize) {
            hasAnyUnrasterizedTile = false
        }
        guard glyphRange.length > 0 else { return }

        ctx.saveGState()
        // `MorphMarkdownHostView.isFlipped == true` makes its backing layer geometry-flipped, so CoreAnimation
        // already composites sublayer bitmap row 0 at the visual top (+Y down).
        if verticalOffset != 0 {
            ctx.translateBy(x: 0, y: -verticalOffset)
        }
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layoutManager.drawBackground(forGlyphRange: glyphRange, at: .zero)
            layoutManager.drawGlyphs(forGlyphRange: glyphRange, at: .zero)
        }
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
    }

    // MARK: On-Demand Interactive NSTextView

    @discardableResult
    private func activateTextView() -> MorphMarkdownNSTextView {
        if let existing = activeTextView {
            return existing
        }
        if abs(textContainer.size.width - bounds.width) > 0.01, bounds.width > 0 {
            textContainer.size = NSSize(width: bounds.width, height: .greatestFiniteMagnitude)
        }
        let tv = MorphMarkdownNSTextView(frame: bounds, textContainer: textContainer)
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = true
        tv.importsGraphics = false
        tv.allowsUndo = false
        tv.drawsBackground = false
        tv.textContainerInset = .zero
        tv.isVerticallyResizable = false
        tv.isHorizontallyResizable = false
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        // ⌘F stays the conversation's own Find in Thread.
        tv.usesFindBar = false
        tv.usesFindPanel = false
        tv.isIncrementalSearchingEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.displaysLinkToolTips = false
        // Links keep the ink and underline the builder gave them; only the pointer changes.
        tv.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        tv.selectedTextAttributes = [.backgroundColor: AnymorphColor.nsTextSelectionBackground]
        tv.delegate = textViewDelegate
        tv.syncContentReference(content)
        tv.updateDragTypeRegistration()
        tv.quoteAction = quoteAction
        tv.quoteSource = quoteSource
        tv.segmentId = segmentId
        tv.askInSideChat = askInSideChat
        tv.openLinkInMorph = openLinkInMorph
        tv.onDidResignFirstResponder = { [weak self, weak tv] in
            self?.handleTextViewResigned(tv)
        }
        textContainer.widthTracksTextView = true
        cursorPolicy.resetOwnership()
        activeTextView = tv
        addSubview(tv)
        setTilesHidden(true)
        syncScrollRegistration()
        return tv
    }

    fileprivate func deactivateSelectionlessTextViewForLiveScroll() {
        guard let tv = activeTextView else { return }
        let hasSelection = tv.selectedRanges.contains { $0.rangeValue.length > 0 }
        guard !hasSelection else { return }
        if window?.firstResponder === tv {
            window?.makeFirstResponder(nil)
        }
        deactivateTextView()
    }

    private func handleTextViewResigned(_ textView: MorphMarkdownNSTextView?) {
        guard let textView, textView === activeTextView else { return }
        deactivateTextView()
    }

    func deactivateTextView() {
        cursorPolicy.resetOwnership()
        guard let tv = activeTextView else { return }
        activeTextView = nil
        tv.onDidResignFirstResponder = nil
        MorphQuoteButton.shared.hide(for: tv)
        tv.delegate = nil
        tv.removeFromSuperview()
        textContainer.textView = nil
        textContainer.widthTracksTextView = false
        if bounds.width > 0 {
            textContainer.size = NSSize(width: bounds.width, height: .greatestFiniteMagnitude)
        }
        setTilesHidden(false)
    }

    // MARK: Pointer & Hover Cursor

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func cursorUpdate(with event: NSEvent) {
        guard activeTextView == nil else {
            super.cursorUpdate(with: event)
            return
        }
        updateHoverCursor(for: event, eventKind: .cursorUpdate)
    }

    override func mouseMoved(with event: NSEvent) {
        guard activeTextView == nil else {
            super.mouseMoved(with: event)
            return
        }
        updateHoverCursor(for: event, eventKind: .mouseMoved)
    }

    override func mouseExited(with event: NSEvent) {
        guard activeTextView == nil else {
            super.mouseExited(with: event)
            return
        }
        updateHoverCursor(for: event, eventKind: .mouseExited)
        super.mouseExited(with: event)
    }

    private func updateHoverCursor(for event: NSEvent, eventKind: MacOverlayCursorPolicy.EventKind) {
        if eventKind != .mouseExited,
           MorphMacLiveScrollCoordinator.isLiveScrolling(in: registeredScrollView ?? enclosingVerticalScrollView()) {
            return
        }
        let hitResult = morphTopmostHit(for: event)
        let hit = hitResult.view
        let isTopmost = hit.map { $0 === self || $0.isDescendant(of: self) } ?? false
        let desired: MacOverlayCursorPolicy.CursorKind
        if isTopmost && eventKind != .mouseExited {
            let point = convert(event.locationInWindow, from: nil)
            desired = isPointOverLink(point) ? .pointingHand : .iBeam
        } else {
            desired = .arrow
        }
        let currentMatches = MorphMacCursorOcclusion.currentCursorMatches(cursorPolicy.appliedCursor)
        let decision = cursorPolicy.evaluateManagedCursor(
            event: eventKind,
            isTopmostHitTarget: isTopmost,
            desiredCursor: desired,
            hitTargetOwnsNativeCursor: hitResult.ownsNativeCursor,
            currentCursorMatchesApplied: currentMatches
        )
        switch decision {
        case .apply(let cursor):
            MorphMacCursorOcclusion.setCursorIfNeeded(kind: cursor)
        case .resetToArrow:
            MorphMacCursorOcclusion.setCursorIfNeeded(.arrow)
        case .ignore:
            break
        }
    }

    private func resolvedLinkHitRects() -> [CGRect] {
        let width = bounds.width
        let scale = layoutManager.pixelScale
        if let cached = cachedLinkRects,
           abs(cachedLinkRectsWidth - width) < 0.01,
           abs(cachedLinkRectsScale - scale) < 0.01 {
            return cached
        }
        guard textStorage.length > 0, width > 0 else {
            cachedLinkRects = []
            cachedLinkRectsWidth = width
            cachedLinkRectsScale = scale
            return []
        }
        if abs(textContainer.size.width - width) > 0.01 {
            textContainer.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        }
        layoutManager.ensureLayout(for: textContainer)
        guard layoutManager.numberOfGlyphs > 0 else {
            cachedLinkRects = []
            cachedLinkRectsWidth = width
            cachedLinkRectsScale = scale
            return []
        }
        var rects: [CGRect] = []
        let fullRange = NSRange(location: 0, length: textStorage.length)
        textStorage.enumerateAttribute(.link, in: fullRange) { value, charRange, _ in
            guard value != nil, charRange.length > 0 else { return }
            let linkGlyphs = layoutManager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
            guard linkGlyphs.length > 0 else { return }
            layoutManager.enumerateLineFragments(forGlyphRange: linkGlyphs) { _, _, container, lineGlyphs, _ in
                let piece = NSIntersectionRange(lineGlyphs, linkGlyphs)
                guard piece.length > 0 else { return }
                let rect = self.layoutManager.boundingRect(forGlyphRange: piece, in: container)
                if !rect.isEmpty {
                    rects.append(rect.insetBy(dx: -2, dy: -2))
                }
            }
        }
        cachedLinkRects = rects
        cachedLinkRectsWidth = width
        cachedLinkRectsScale = scale
        return rects
    }

    private func isPointOverLink(_ point: NSPoint) -> Bool {
        // Fast O(1) exit when no links exist; otherwise hit-test precomputed per-width link glyph rects
        // so 120Hz mouseMoved never invokes TextKit ensureLayout or glyphIndex.
        guard content?.hasLinks == true, textStorage.length > 0, bounds.contains(point) else { return false }
        let rects = resolvedLinkHitRects()
        for rect in rects {
            if rect.contains(point) {
                return true
            }
        }
        return false
    }

    override func mouseDown(with event: NSEvent) {
        let tv = activateTextView()
        window?.makeFirstResponder(tv)
        tv.mouseDown(with: event)
        let hasSelection = tv.selectedRanges.contains { $0.rangeValue.length > 0 }
        if window?.firstResponder !== tv {
            deactivateTextView()
        } else if !hasSelection {
            // Plain click / link click without drag-selection: release firstResponder and return immediately
            // to 120fps static CALayer tiles.
            if window?.firstResponder === tv {
                window?.makeFirstResponder(nil)
            }
            deactivateTextView()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let tv = activateTextView()
        window?.makeFirstResponder(tv)
        return tv.menu(for: event)
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool {
        activeTextView == nil
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        activeTextView == nil ? .staticText : nil
    }

    override func accessibilityValue() -> Any? {
        activeTextView == nil ? textStorage.string : nil
    }
}

// MARK: SwiftUI bridge

/// One run of prose as cached static CoreAnimation tiles while scrolling, activating a selectable `NSTextView` on
/// click or drag, sized to its text at the width SwiftUI offers.
struct MorphSelectableMarkdownTextView: NSViewRepresentable {
    let content: MorphSelectableMarkdownContent
    let openFileLocation: MorphOpenFileLocationAction?
    var segmentId: Int? = nil
    var findRanges: [CodeFindRange] = []
    var findFocusToken: Int = 0
    var findAlwaysCenter: Bool = true
    var quoteJumpRange: Range<Int>? = nil
    var quoteJumpSeq: Int = 0
    var headingScrollBlockId: Int? = nil
    var headingScrollSeq: Int = 0
    var headingScrollTopInset: CGFloat = 0
    @Environment(\.morphQuoteSelection) private var quoteSelection
    @Environment(\.morphQuoteSource) private var quoteSource
    @Environment(\.morphAskInSideChat) private var askInSideChat
    @Environment(\.morphOpenLinkInMorph) private var openLinkInMorph

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> MorphMarkdownHostView {
        let host = MorphMarkdownHostView(frame: .zero)
        // Seed pixelScale before `setContent` so 1× external displays never invalidate full TextKit layout on first size probe.
        host.layoutManager.pixelScale = max(1, context.environment.displayScale)
        context.coordinator.openFileLocation = openFileLocation
        context.coordinator.openURL = context.environment.openURL
        host.textViewDelegate = context.coordinator
        host.setContent(content)
        host.quoteAction = quoteSelection
        host.quoteSource = quoteSource
        host.segmentId = segmentId
        host.askInSideChat = askInSideChat
        if host.openLinkInMorph != openLinkInMorph {
            host.openLinkInMorph = openLinkInMorph
        }
        host.setFindHighlights(findRanges, focusToken: findFocusToken, alwaysCenter: findAlwaysCenter)
        host.setQuoteJumpSelection(range: quoteJumpRange, seq: quoteJumpSeq)
        host.setHeadingScrollTarget(blockId: headingScrollBlockId, seq: headingScrollSeq, topInset: headingScrollTopInset)
        return host
    }

    func updateNSView(_ host: MorphMarkdownHostView, context: Context) {
        context.coordinator.openFileLocation = openFileLocation
        context.coordinator.openURL = context.environment.openURL
        host.textViewDelegate = context.coordinator
        host.setContent(content)
        if host.quoteAction != quoteSelection {
            host.quoteAction = quoteSelection
        }
        host.quoteSource = quoteSource
        host.segmentId = segmentId
        host.askInSideChat = askInSideChat
        if host.openLinkInMorph != openLinkInMorph {
            host.openLinkInMorph = openLinkInMorph
        }
        host.setFindHighlights(findRanges, focusToken: findFocusToken, alwaysCenter: findAlwaysCenter)
        host.setQuoteJumpSelection(range: quoteJumpRange, seq: quoteJumpSeq)
        host.setHeadingScrollTarget(blockId: headingScrollBlockId, seq: headingScrollSeq, topInset: headingScrollTopInset)
    }

    static func dismantleNSView(_ host: MorphMarkdownHostView, coordinator: Coordinator) {
        host.deactivateTextView()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView host: MorphMarkdownHostView, context: Context) -> CGSize? {
        let displayScale = context.environment.displayScale
        guard let width = proposal.width, width > 0, width < Self.unboundedWidth else {
            // Asked for its ideal size: lines as long as the text likes, as wide as the longest.
            return host.fittingSize(width: Self.unboundedWidth, displayScale: displayScale)
        }
        // The full offered width, so a drag can start in the margin beside a short line.
        return CGSize(width: width, height: host.fittingSize(width: width, displayScale: displayScale).height)
    }

    private static let unboundedWidth: CGFloat = 100_000

    final class Coordinator: NSObject, NSTextViewDelegate {
        var openFileLocation: MorphOpenFileLocationAction?
        var openURL: OpenURLAction?

        func textViewDidChangeSelection(_ notification: Notification) {
            (notification.object as? MorphMarkdownNSTextView)?.selectionDidChange()
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
            guard let url else { return false }
            if url.scheme == nil && openFileLocation == nil {
                openURL?(url)
                return true
            }
            if let location = MorphFileLink.location(from: url) {
                openFileLocation?(path: location.path, line: location.line)
                return true
            }
            return false
        }
    }
}
#endif
