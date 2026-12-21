import Foundation

public extension NSAttributedString.Key {
    /// Text written in place of a run when copied, such as `- ` for a drawn bullet or `---` for a rule.
    static let morphCopyText = NSAttributedString.Key("ai.anymorph.markdown.copyText")
    /// Inline Markdown flags as letters: `c` code, `b` bold, `i` italic, `s` strikethrough.
    static let morphInlineMarkdown = NSAttributedString.Key("ai.anymorph.markdown.inline")
    /// Heading level (`1...6`) on a heading paragraph.
    static let morphHeadingLevel = NSAttributedString.Key("ai.anymorph.markdown.headingLevel")
    /// Quote nesting depth (`1+`) on every paragraph inside a Markdown blockquote.
    static let morphQuoteDepth = NSAttributedString.Key("ai.anymorph.markdown.quoteDepth")
    /// Foundation-safe mirror of AppKit/UIKit `NSLinkAttributeName` (`"NSLink"`).
    static let morphLink = NSAttributedString.Key("NSLink")
}

/// Pure Foundation text extraction for selectable Markdown text views (`MorphMarkdownNSTextView` on macOS and
/// `MorphMarkdownUITextView` on iOS): turns selected UTF-16 ranges into clean clipboard plain text, quoted
/// Markdown, or searchable text without leaking custom attributes or attachment placeholders.
public enum MorphSelectableTextExtraction {
    /// Clamps `range` to `0...length`, returning `nil` when empty or invalid.
    public static func clampedNSRange(_ range: NSRange, length: Int) -> NSRange? {
        guard length > 0, range.location != NSNotFound, range.location >= 0, range.length > 0 else { return nil }
        guard range.location < length else { return nil }
        let safeLength = min(range.length, length - range.location)
        guard safeLength > 0 else { return nil }
        return NSRange(location: range.location, length: safeLength)
    }

    /// Clamps a UTF-16 `Range<Int>` to `0...length`, returning `nil` when empty or out of bounds.
    public static func clampedUTF16Range(_ range: Range<Int>, length: Int) -> NSRange? {
        guard length > 0 else { return nil }
        let lower = max(0, min(range.lowerBound, length))
        let upper = max(lower, min(range.upperBound, length))
        guard lower < upper else { return nil }
        return NSRange(location: lower, length: upper - lower)
    }

    /// Extracts clean plain text for a single selection range.
    public static func plainText(in range: NSRange, of attributed: NSAttributedString) -> String {
        plainText(in: [range], of: attributed)
    }

    /// Extracts clean plain text for one or more selection ranges: drawn list markers become Markdown markers,
    /// horizontal rules become `---`, soft line separators become `\n`, and stray placeholder characters are removed.
    public static func plainText(in ranges: [NSRange], of attributed: NSAttributedString) -> String {
        let totalLength = attributed.length
        guard totalLength > 0 else { return "" }
        let string = attributed.string as NSString
        var pieces: [String] = []
        for raw in ranges {
            guard let range = clampedNSRange(raw, length: totalLength) else { continue }
            var piece = ""
            var index = range.location
            let end = NSMaxRange(range)
            while index < end {
                var effective = NSRange()
                let replacement = attributed.attribute(
                    .morphCopyText,
                    at: index,
                    longestEffectiveRange: &effective,
                    in: range
                ) as? String
                if let replacement {
                    piece += replacement
                } else {
                    let chunk = string.substring(with: effective)
                        .replacingOccurrences(of: "\u{200B}", with: "")
                        .replacingOccurrences(of: "\u{FFFC}", with: "")
                    piece += chunk
                }
                index = NSMaxRange(effective)
            }
            pieces.append(piece.replacingOccurrences(of: "\u{2028}", with: "\n"))
        }
        return pieces.joined(separator: "\n")
    }

    /// Extracts visible searchable text for one or more selection ranges, excluding drawn list markers and rules.
    public static func searchText(in ranges: [NSRange], of attributed: NSAttributedString) -> String {
        let totalLength = attributed.length
        guard totalLength > 0 else { return "" }
        let string = attributed.string as NSString
        var pieces: [String] = []
        for raw in ranges {
            guard let range = clampedNSRange(raw, length: totalLength) else { continue }
            var piece = ""
            var index = range.location
            let end = NSMaxRange(range)
            while index < end {
                var effective = NSRange()
                let isMarker = attributed.attribute(
                    .morphCopyText,
                    at: index,
                    longestEffectiveRange: &effective,
                    in: range
                ) != nil
                if !isMarker {
                    let chunk = string.substring(with: effective)
                        .replacingOccurrences(of: "\u{200B}", with: "")
                        .replacingOccurrences(of: "\u{FFFC}", with: "")
                    piece += chunk
                }
                index = NSMaxRange(effective)
            }
            pieces.append(piece.replacingOccurrences(of: "\u{2028}", with: "\n"))
        }
        return pieces.joined(separator: "\n")
    }

    /// Reconstructs Markdown for one selection range (for Quote in Reply and Ask in Side Chat).
    public static func markdownText(
        in range: NSRange,
        of attributed: NSAttributedString,
        formatLink: (URL) -> String = { $0.absoluteString }
    ) -> String {
        markdownText(in: [range], of: attributed, formatLink: formatLink)
    }

    /// Reconstructs Markdown for one or more selection ranges, preserving headings, quotes, list markers, and
    /// inline Markdown styles.
    public static func markdownText(
        in ranges: [NSRange],
        of attributed: NSAttributedString,
        formatLink: (URL) -> String = { $0.absoluteString }
    ) -> String {
        let totalLength = attributed.length
        guard totalLength > 0 else { return "" }
        let text = attributed.string as NSString
        var sections: [String] = []
        for raw in ranges {
            guard let range = clampedNSRange(raw, length: totalLength) else { continue }
            var lines: [String] = []
            var lineStart = range.location
            var index = range.location
            let end = NSMaxRange(range)
            while index <= end {
                if index == end || (isLineBreak(text.character(at: index)) && text.character(at: index) != 0x200B) {
                    let line = NSRange(location: lineStart, length: index - lineStart)
                    lines.append(markdownLine(line, of: attributed, text: text, formatLink: formatLink))
                    lineStart = index + 1
                }
                index += 1
            }
            sections.append(lines.joined(separator: "\n"))
        }
        return sections.joined(separator: "\n")
    }

    private static func isLineBreak(_ unit: unichar) -> Bool {
        unit == 0x0A || unit == 0x2028 || unit == 0x2029 || unit == 0x200B
    }

    private static func markdownLine(
        _ line: NSRange,
        of attributed: NSAttributedString,
        text: NSString,
        formatLink: (URL) -> String
    ) -> String {
        var prefix = ""
        let startsLine = line.location == 0 || isLineBreak(text.character(at: line.location - 1))
        if startsLine, line.location < attributed.length {
            if let depth = attributed.attribute(.morphQuoteDepth, at: line.location, effectiveRange: nil) as? Int, depth > 0 {
                prefix += String(repeating: "> ", count: depth)
            }
            let startsParagraph = line.location == 0 || text.character(at: line.location - 1) == 0x0A
            if startsParagraph, let level = attributed.attribute(.morphHeadingLevel, at: line.location, effectiveRange: nil) as? Int {
                prefix += String(repeating: "#", count: max(1, min(level, 6))) + " "
            }
        }
        guard line.length > 0 else { return prefix.trimmingCharacters(in: .whitespaces) }

        struct Run {
            var range: NSRange
            let copyText: String?
            let markdown: String
            let link: URL?
        }

        var runs: [Run] = []
        attributed.enumerateAttributes(in: line) { attributes, range, _ in
            let copyText = attributes[.morphCopyText] as? String
            let markdown = attributes[.morphInlineMarkdown] as? String ?? ""
            let link = (attributes[.morphLink] as? URL) ?? (attributes[.morphLink] as? String).flatMap(URL.init(string:))
            if var last = runs.last,
               last.copyText == nil,
               copyText == nil,
               last.markdown == markdown,
               last.link == link,
               NSMaxRange(last.range) == range.location {
                last.range.length += range.length
                runs[runs.count - 1] = last
            } else {
                runs.append(Run(range: range, copyText: copyText, markdown: markdown, link: link))
            }
        }

        var out = prefix
        var index = 0
        while index < runs.count {
            let run = runs[index]
            if let copyText = run.copyText {
                var span = run.range
                while index + 1 < runs.count,
                      runs[index + 1].copyText == copyText,
                      NSMaxRange(span) == runs[index + 1].range.location {
                    index += 1
                    span.length += runs[index].range.length
                }
                out += copyText
                index += 1
                continue
            }
            let raw = text.substring(with: run.range)
                .replacingOccurrences(of: "\u{200B}", with: "")
                .replacingOccurrences(of: "\u{FFFC}", with: "")
            out += inlineMarkdown(raw, markdown: run.markdown, link: run.link, formatLink: formatLink)
            index += 1
        }
        return out
    }

    private static func inlineMarkdown(
        _ raw: String,
        markdown: String,
        link: URL?,
        formatLink: (URL) -> String
    ) -> String {
        guard !raw.isEmpty else { return raw }
        if markdown.contains("c") {
            let fence = raw.contains("`") ? "``" : "`"
            let padded = raw.contains("`") ? " \(raw) " : raw
            return fence + padded + fence
        }
        let core = raw.trimmingCharacters(in: .whitespaces)
        guard !core.isEmpty else { return raw }
        let leading = String(raw.prefix(while: { $0.isWhitespace }))
        let trailing = String(raw.reversed().prefix(while: { $0.isWhitespace }).reversed())
        var marked = core
        if markdown.contains("s") { marked = "~~\(marked)~~" }
        switch (markdown.contains("b"), markdown.contains("i")) {
        case (true, true): marked = "***\(marked)***"
        case (true, false): marked = "**\(marked)**"
        case (false, true): marked = "*\(marked)*"
        case (false, false): break
        }
        if let link {
            marked = "[\(marked)](\(formatLink(link)))"
        }
        return leading + marked + trailing
    }
}
