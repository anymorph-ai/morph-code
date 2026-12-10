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
    /// `defaults write ai.anymorph.morphcode morph.code.selectableMarkdown -bool NO` brings back one view per block.
    static let defaultsKey = "morph.code.selectableMarkdown"
    static let isEnabled: Bool = UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
}

// MARK: Segments

extension MorphMarkdownText {
    /// A run of prose blocks drawn as one selectable text view, or a block that stays its own SwiftUI view.
    struct SelectableSegment: Identifiable {
        enum Content {
            case text([Block])
            case block(Block)
        }

        let id: Int
        /// Space above the segment, the same gap the block it starts with gets in the one-view-per-block layout.
        let topGap: CGFloat
        let content: Content
    }

    nonisolated static func selectableSegments(_ blocks: [Block], preserveLineBreaks: Bool) -> [SelectableSegment] {
        var segments: [SelectableSegment] = []
        var run: [Block] = []
        var runGap: CGFloat = 0

        func flush() {
            guard let first = run.first else { return }
            segments.append(SelectableSegment(id: first.id, topGap: runGap, content: .text(run)))
            run = []
        }

        for (index, block) in blocks.enumerated() {
            let previous = index > 0 ? blocks[index - 1].layoutKind : nil
            let gap = CGFloat(MorphMarkdownLayout.topSpacing(previous: previous, current: block.layoutKind))
            if isProse(block, preserveLineBreaks: preserveLineBreaks) {
                if run.isEmpty { runGap = gap }
                run.append(block)
            } else {
                flush()
                segments.append(SelectableSegment(id: block.id, topGap: gap, content: .block(block)))
            }
        }
        flush()
        return segments
    }

    /// Whether a block can live inside the text view. A quote can when everything in it can.
    nonisolated static func isProse(_ block: Block, preserveLineBreaks: Bool) -> Bool {
        switch block {
        case .heading, .paragraph, .bullet, .task, .numbered, .rule:
            return true
        case .quote(_, let text):
            return parse(text, skipDuplicateTitle: nil, preserveLineBreaks: preserveLineBreaks)
                .allSatisfy { isProse($0, preserveLineBreaks: preserveLineBreaks) }
        case .code, .images, .table:
            return false
        }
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
    /// Text written in place of the run when it is copied, such as `- ` for a drawn bullet.
    static let morphCopyText = NSAttributedString.Key("ai.anymorph.markdown.copyText")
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
    static var primary: NSColor { NSColor(AnymorphColor.fgPrimary) }
    static var secondary: NSColor { NSColor(AnymorphColor.fgSecondary) }
    static var tertiary: NSColor { NSColor(AnymorphColor.fgTertiary) }
    static var link: NSColor { NSColor(AnymorphColor.fgLink) }
    static var code: NSColor { NSColor(AnymorphColor.fgPrimary.opacity(0.92)) }
    static var inlineCodeFill: NSColor { NSColor(AnymorphColor.bgInlineCode) }
    static var inlineCodeStroke: NSColor { NSColor(AnymorphColor.strokeInlineCode) }
    static var quoteBar: NSColor { NSColor(AnymorphColor.strokeBase) }
    static var rule: NSColor { NSColor(AnymorphColor.strokeLight) }
}

// MARK: Content

/// A run of prose blocks as attributed text, shared by every view that shows the same blocks.
@MainActor
final class MorphSelectableMarkdownContent {
    let attributed: NSAttributedString
    /// Sizes measured per container width and screen, so a view made again sizes itself without laying out again.
    var sizes: [SizeKey: CGSize] = [:]

    struct SizeKey: Hashable {
        let width: CGFloat
        let scale: CGFloat
    }

    private init(attributed: NSAttributedString) {
        self.attributed = attributed
    }

    private struct Key: Hashable {
        let blocks: [MorphMarkdownText.Block]
        let scale: AnymorphTypeScale
        let defaultColor: Color
        let preserveLineBreaks: Bool
        let linkFiles: Bool
        let displayScale: CGFloat
    }

    private struct Entry {
        let content: MorphSelectableMarkdownContent
        var lastUsed: UInt64
    }

    private static var cache: [Key: Entry] = [:]
    private static var tick: UInt64 = 0
    private static let maxEntries = 512

    static func make(
        blocks: [MorphMarkdownText.Block],
        scale: AnymorphTypeScale,
        defaultColor: Color,
        preserveLineBreaks: Bool,
        linkFiles: Bool,
        displayScale: CGFloat,
        cache useCache: Bool = true
    ) -> MorphSelectableMarkdownContent {
        func build() -> MorphSelectableMarkdownContent {
            var builder = MorphSelectableMarkdownBuilder(
                scale: scale,
                preserveLineBreaks: preserveLineBreaks,
                linkFiles: linkFiles,
                displayScale: displayScale
            )
            builder.appendBlocks(
                blocks,
                firstGap: 0,
                context: .init(defaultColor: NSColor(defaultColor), indent: 0, quoteIds: [])
            )
            return MorphSelectableMarkdownContent(attributed: builder.output)
        }

        guard useCache else { return build() }
        let key = Key(
            blocks: blocks,
            scale: scale,
            defaultColor: defaultColor,
            preserveLineBreaks: preserveLineBreaks,
            linkFiles: linkFiles,
            displayScale: displayScale
        )
        tick &+= 1
        if var hit = cache[key] {
            hit.lastUsed = tick
            cache[key] = hit
            return hit.content
        }
        if cache.count >= maxEntries {
            let oldest = cache.sorted { $0.value.lastUsed < $1.value.lastUsed }.prefix(maxEntries / 4)
            for (staleKey, _) in oldest {
                cache.removeValue(forKey: staleKey)
            }
        }
        let content = build()
        cache[key] = Entry(content: content, lastUsed: tick)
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
    let output = NSMutableAttributedString()
    private var nextQuoteId = 0
    private var lastParagraphAttributes: [NSAttributedString.Key: Any] = [:]
    private var metricsByFont: [NSFont: MorphFontMetrics] = [:]

    private static let openingBrackets: Set<Character> = ["(", "[", "{", "“", "‘"]
    private static let closingPunctuation: Set<Character> = [")", "]", "}", ",", ".", ":", ";", "!", "?", "”", "’"]

    init(scale: AnymorphTypeScale, preserveLineBreaks: Bool, linkFiles: Bool, displayScale: CGFloat) {
        self.scale = scale
        self.preserveLineBreaks = preserveLineBreaks
        self.linkFiles = linkFiles
        self.displayScale = max(1, displayScale)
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
        case .heading(_, let level, let text):
            let headingScale = MorphMarkdownText.headingScale(for: level, baseScale: scale)
            let color = level >= 6 ? MorphMarkdownInk.secondary : MorphMarkdownInk.primary
            let body = inline(text, scale: headingScale, weight: .semibold, color: color)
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
                style: Self.paragraphStyle(firstLine: leading + (column - markerWidth) / 2, head: textStart, tab: textStart),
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
            let nested = MorphMarkdownText.parse(text, skipDuplicateTitle: nil, preserveLineBreaks: preserveLineBreaks)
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

        case .code, .images, .table:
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
        }
        body.addAttributes(attributes, range: whole)
        output.append(body)
        let separatorFont = Self.font(scale, weight: .regular)
        attributes[.font] = separatorFont
        attributes[.morphFontMetrics] = fontMetrics(separatorFont)
        lastParagraphAttributes = attributes
    }

    /// One metrics object per font, so runs in the same font share it.
    private mutating func fontMetrics(_ font: NSFont) -> MorphFontMetrics {
        if let known = metricsByFont[font] {
            return known
        }
        let metrics = MorphFontMetrics(font: font)
        metricsByFont[font] = metrics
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
                    let bold = NSFont.systemFont(ofSize: scale.size, weight: .bold)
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
        let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.italic))
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }

    /// A marker's width as SwiftUI sizes its `Text`: rounded up to the pixel grid, which decides where the item's
    /// text starts once the marker outgrows its column (`10.` and on).
    private func width(_ text: String, font: NSFont) -> CGFloat {
        let width = NSAttributedString(string: text, attributes: [.font: font]).size().width
        return (width * displayScale).rounded(.up) / displayScale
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

    /// Pixels per point of the screen the text is on. SwiftUI rounds each block's height up to whole pixels, and the
    /// blocks below move with it, so the line boxes do the same.
    var pixelScale: CGFloat = 2 {
        didSet {
            guard pixelScale != oldValue, let storage = textStorage else { return }
            invalidateLayout(forCharacterRange: NSRange(location: 0, length: storage.length), actualCharacterRange: nil)
        }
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

        let text = storage.mutableString
        let paragraph = text.paragraphRange(for: NSRange(location: characters.location, length: 0))
        let isFirstLine = characters.location == paragraph.location
        let isLastLine = NSMaxRange(characters) >= NSMaxRange(paragraph)
        let line = metrics.isFixed ? metrics.fallback : Self.lineBox(in: characters, of: storage, fallback: metrics.fallback)
        let before = isFirstLine ? metrics.spacingBefore : 0
        let top = lineFragmentRect.pointee.minY + before
        var content = line.ascent + line.descent
        if isLastLine {
            // The block ends on the pixel grid, as SwiftUI's `Text` frame does.
            let blockTop = isFirstLine ? top : self.blockTop(paragraph) ?? top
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
    private static func lineBox(in characters: NSRange, of storage: NSTextStorage, fallback: MorphFontMetrics) -> MorphFontMetrics {
        let text = storage.mutableString
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var found = false
        storage.enumerateAttribute(.morphFontMetrics, in: characters) { value, range, _ in
            guard let metrics = value as? MorphFontMetrics else { return }
            var hasText = false
            for index in range.location..<NSMaxRange(range) {
                let unit = text.character(at: index)
                if unit != 0x0A && unit != 0x2028 && unit != 0x2029 {
                    hasText = true
                    break
                }
            }
            guard hasText else { return }
            ascent = max(ascent, metrics.ascent)
            descent = max(descent, metrics.descent)
            found = true
        }
        return found ? MorphFontMetrics(ascent: ascent, descent: descent) : fallback
    }

    // MARK: Decorations

    /// Draws underlines where SwiftUI does: at the drawn font's underline offset and thickness rounded to the 2x
    /// pixel grid. TextKit snaps them differently, a point higher under Latin text and half a point under Hangul.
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
              let font = storage.attribute(.font, at: character, effectiveRange: nil) as? NSFont,
              let container = textContainer(forGlyphAt: glyphRange.location, effectiveRange: nil)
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
        let offset = Self.pixelRounded(-font.underlinePosition - font.underlineThickness / 2)
        let thickness = max(0.5, Self.pixelRounded(font.underlineThickness))
        let bounds = boundingRect(forGlyphRange: glyphRange, in: container)
        ink.setFill()
        NSRect(
            x: containerOrigin.x + bounds.minX,
            y: containerOrigin.y + baseline + offset,
            width: bounds.width,
            height: thickness
        ).fill()
    }

    private static func pixelRounded(_ value: CGFloat) -> CGFloat {
        (value * 2).rounded() / 2
    }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        if let storage = textStorage, storage.length > 0, let context = NSGraphicsContext.current?.cgContext {
            let visible = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
            drawQuoteBars(storage: storage, origin: origin, in: context)
            drawRules(storage: storage, visible: visible, origin: origin, in: context)
            drawPills(storage: storage, visible: visible, origin: origin, in: context)
        }
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }

    private func drawPills(storage: NSTextStorage, visible: NSRange, origin: NSPoint, in context: CGContext) {
        let fill = MorphMarkdownInk.inlineCodeFill.cgColor
        let stroke = MorphMarkdownInk.inlineCodeStroke.cgColor
        let hPad = Self.pillHorizontalPadding
        let vPad = Self.pillVerticalPadding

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
                let path = Path(roundedRect: pill, cornerRadius: Self.pillRadius, style: .continuous).cgPath
                context.addPath(path)
                context.setFillColor(fill)
                context.fillPath()
                context.addPath(path)
                context.setStrokeColor(stroke)
                context.setLineWidth(0.75)
                context.strokePath()
            }
        }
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
        guard !extents.isEmpty else { return }
        context.setFillColor(MorphMarkdownInk.quoteBar.cgColor)
        for (_, extent) in extents where !extent.rect.isNull {
            context.fill(CGRect(
                x: origin.x + CGFloat(extent.level) * 12,
                y: origin.y + extent.rect.minY,
                width: 2,
                height: extent.rect.height
            ))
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

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        let name = checked ? "checkmark.square.fill" : "square"
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium)) else { return }
        // Resolve the ink for the view's appearance before the image is drawn off to the side.
        var ink = checked ? MorphMarkdownInk.primary : MorphMarkdownInk.secondary
        (controlView?.effectiveAppearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
            ink = ink.usingColorSpace(.sRGB) ?? ink
        }
        // The symbol is a mask: `.sourceIn` keeps the ink's own alpha instead of letting the black template show.
        let tinted = NSImage(size: symbol.size, flipped: false) { rect in
            symbol.draw(in: rect)
            ink.set()
            rect.fill(using: .sourceIn)
            return true
        }
        tinted.draw(in: cellFrame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

// MARK: Text view

/// The read-only text view: selects, copies plain text, follows links and hands typing back to the composer.
final class MorphMarkdownNSTextView: NSTextView {
    private(set) var content: MorphSelectableMarkdownContent?

    func setContent(_ newContent: MorphSelectableMarkdownContent) {
        guard newContent !== content else { return }
        content = newContent
        textStorage?.setAttributedString(newContent.attributed)
    }

    /// The text's size at `width`, measured on this view's own container so drawing reuses the layout.
    func fittingSize(width: CGFloat, displayScale: CGFloat) -> CGSize {
        let scale = max(1, displayScale)
        let width = (width * scale).rounded() / scale
        let key = MorphSelectableMarkdownContent.SizeKey(width: width, scale: scale)
        guard let layoutManager = layoutManager as? MorphMarkdownLayoutManager, let textContainer else { return .zero }
        // Even a cached size needs the grid set here, or this view would draw on another grid than it was sized on.
        layoutManager.pixelScale = scale
        if let size = content?.sizes[key] {
            return size
        }
        if textContainer.size.width != width {
            textContainer.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        }
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        let size = CGSize(
            width: (used.maxX * scale).rounded(.up) / scale,
            height: (used.maxY * scale - 0.001).rounded(.up) / scale
        )
        content?.sizes[key] = size
        return size
    }

    // MARK: Selection

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            // One selection at a time across the conversation, as with SwiftUI text.
            setSelectedRange(NSRange(location: selectedRange().location, length: 0))
        }
        return resigned
    }

    /// The selection as plain text: drawn list markers become Markdown markers, rules `---`.
    var selectedPlainText: String {
        guard let storage = textStorage else { return "" }
        let string = storage.string as NSString
        var pieces: [String] = []
        for value in selectedRanges {
            let range = value.rangeValue
            guard range.length > 0 else { continue }
            var piece = ""
            var index = range.location
            while index < NSMaxRange(range) {
                var effective = NSRange()
                let replacement = storage.attribute(.morphCopyText, at: index, longestEffectiveRange: &effective, in: range) as? String
                if let replacement {
                    piece += replacement
                } else {
                    piece += string.substring(with: effective)
                }
                index = NSMaxRange(effective)
            }
            pieces.append(piece.replacingOccurrences(of: "\u{2028}", with: "\n"))
        }
        return pieces.joined(separator: "\n")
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

    // MARK: Ask in Side Chat

    /// Asks about the selection in the thread's side chat, when the conversation offers it.
    var askInSideChat: MorphAskInSideChatAction?

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        guard askInSideChat != nil, !selectedPlainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return menu
        }
        let item = NSMenuItem(title: L("Ask in Side Chat"), action: #selector(askSelectionInSideChat(_:)), keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: "bubble.left.and.bubble.right", accessibilityDescription: nil)
        menu.insertItem(item, at: 0)
        menu.insertItem(.separator(), at: 1)
        return menu
    }

    @objc private func askSelectionInSideChat(_ sender: Any?) {
        let text = selectedPlainText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        askInSideChat?(text)
    }

    /// The text selected in an answer of the key window, for ⌘⌥S to take along into a side chat.
    @MainActor
    static func keyWindowSelection() -> String? {
        guard let textView = NSApp.keyWindow?.firstResponder as? MorphMarkdownNSTextView else { return nil }
        let text = textView.selectedPlainText.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

// MARK: SwiftUI bridge

/// One run of prose as a selectable `NSTextView`, sized to its text at the width SwiftUI offers.
struct MorphSelectableMarkdownTextView: NSViewRepresentable {
    let content: MorphSelectableMarkdownContent
    let openFileLocation: MorphOpenFileLocationAction?
    var askInSideChat: MorphAskInSideChatAction? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> MorphMarkdownNSTextView {
        let storage = NSTextStorage()
        let layoutManager = MorphMarkdownLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)

        let textView = MorphMarkdownNSTextView(frame: .zero, textContainer: container)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.importsGraphics = false
        textView.allowsUndo = false
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        // ⌘F stays the conversation's own Find in Thread.
        textView.usesFindBar = false
        textView.usesFindPanel = false
        textView.isIncrementalSearchingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.displaysLinkToolTips = false
        // Links keep the ink and underline the builder gave them; only the pointer changes.
        textView.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        textView.selectedTextAttributes = [.backgroundColor: NSColor.selectedTextBackgroundColor]
        textView.delegate = context.coordinator
        textView.setContent(content)
        textView.updateDragTypeRegistration()
        context.coordinator.openFileLocation = openFileLocation
        textView.askInSideChat = askInSideChat
        return textView
    }

    func updateNSView(_ textView: MorphMarkdownNSTextView, context: Context) {
        context.coordinator.openFileLocation = openFileLocation
        textView.askInSideChat = askInSideChat
        textView.setContent(content)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView textView: MorphMarkdownNSTextView, context: Context) -> CGSize? {
        let displayScale = context.environment.displayScale
        guard let width = proposal.width, width > 0, width < Self.unboundedWidth else {
            // Asked for its ideal size: lines as long as the text likes, as wide as the longest.
            return textView.fittingSize(width: Self.unboundedWidth, displayScale: displayScale)
        }
        // The full offered width, so a drag can start in the margin beside a short line.
        return CGSize(width: width, height: textView.fittingSize(width: width, displayScale: displayScale).height)
    }

    private static let unboundedWidth: CGFloat = 100_000

    final class Coordinator: NSObject, NSTextViewDelegate {
        var openFileLocation: MorphOpenFileLocationAction?

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
            guard let url else { return false }
            if let location = MorphFileLink.location(from: url) {
                openFileLocation?(path: location.path, line: location.line)
                return true
            }
            return false
        }
    }
}
#endif
