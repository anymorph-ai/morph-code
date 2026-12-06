import Foundation

/// Pure layout rules for `MorphMarkdownText`: distinguishes standalone emphasis lead lines (such as
/// `**Next: ...**` or `**PR #125 배포 완료**`) from ordinary paragraphs and computes hierarchical top
/// spacing between adjacent blocks so line wraps, list items, paragraphs, and sections read at distinct
/// visual rhythms.
public enum MorphMarkdownLayout {
    public enum BlockKind: Equatable, Sendable {
        case heading(Int)
        case paragraph(isStandaloneEmphasis: Bool)
        case bullet
        case task
        case numbered
        case quote
        case code
        case images
        case rule
        case table

        public var isList: Bool {
            switch self {
            case .bullet, .task, .numbered:
                return true
            default:
                return false
            }
        }
    }

    /// Returns true when a trimmed paragraph is a single bold span (e.g. `**Next: ...**`),
    /// which acts as a compact subheading above its explanation or list.
    /// Rejects paragraphs that merely start and end with separate bold spans like `**A** and **B**`,
    /// or multi-line paragraphs.
    public static func isStandaloneEmphasisParagraph(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\n") else { return false }

        for delimiter in ["**", "__"] {
            guard trimmed.hasPrefix(delimiter), trimmed.hasSuffix(delimiter),
                  trimmed.count > delimiter.count * 2 else {
                continue
            }
            let innerStart = trimmed.index(trimmed.startIndex, offsetBy: delimiter.count)
            let innerEnd = trimmed.index(trimmed.endIndex, offsetBy: -delimiter.count)
            let inner = trimmed[innerStart..<innerEnd]
            guard !inner.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            // If the delimiter appears again inside, this is two separate spans (`**A** ... **B**`).
            if !inner.contains(delimiter) {
                return true
            }
        }
        return false
    }

    /// Top spacing (in points) before `current` given the immediately preceding block.
    /// Keeps line wraps tightest, list items moderately separated, paragraphs and block containers
    /// clearly separated, and headings / standalone emphasis lines anchored tightly to what follows them.
    public static func topSpacing(previous: BlockKind?, current: BlockKind) -> Double {
        guard let previous else { return 0 }

        switch current {
        case .heading(let level):
            switch level {
            case 1: return 22
            case 2: return 18
            default: return 16
            }

        case .paragraph(let isStandaloneEmphasis) where isStandaloneEmphasis:
            if case .heading = previous {
                return 8
            }
            return 16

        default:
            break
        }

        if case .heading = previous {
            return 8
        }

        if case .paragraph(let wasEmphasis) = previous, wasEmphasis {
            return current.isList ? 8 : 6
        }

        if previous.isList && current.isList {
            return 9
        }

        switch current {
        case .rule:
            return 14
        case .code, .table, .quote, .images:
            return 14
        case .paragraph, .bullet, .task, .numbered, .heading:
            return 14
        }
    }

    /// Escapes standalone single tildes (`~`) outside backtick code spans so Foundation's GFM parser does not
    /// misread range/approximation notation like `~70~80ms` as strikethrough, while preserving standard `~~strike~~`.
    public static func escapeSingleTildeStrikethrough(_ raw: String) -> String {
        guard raw.contains("~") else { return raw }

        let chars = Array(raw)
        var out = ""
        out.reserveCapacity(raw.count + 4)

        var i = 0
        var inCodeTickCount = 0

        while i < chars.count {
            let c = chars[i]

            // Track backtick code spans (supports single or multi-backtick fences like ``a`b``).
            if c == "`" {
                var run = 0
                while i + run < chars.count, chars[i + run] == "`" {
                    run += 1
                }
                for _ in 0..<run { out.append("`") }
                if inCodeTickCount == 0 {
                    inCodeTickCount = run
                } else if inCodeTickCount == run {
                    inCodeTickCount = 0
                }
                i += run
                continue
            }

            if inCodeTickCount == 0 {
                // Preserve existing backslash escapes such as `\~` or `\`` verbatim.
                if c == "\\", i + 1 < chars.count {
                    out.append(c)
                    out.append(chars[i + 1])
                    i += 2
                    continue
                }

                if c == "~" {
                    var run = 0
                    while i + run < chars.count, chars[i + run] == "~" {
                        run += 1
                    }
                    if run == 1 {
                        out.append("\\~")
                    } else {
                        for _ in 0..<run { out.append("~") }
                    }
                    i += run
                    continue
                }
            }

            out.append(c)
            i += 1
        }
        return out
    }

    /// Minimum readable width per table column before switching to horizontal scrolling.
    public static func tableColumnMinimumWidth(columnCount: Int) -> Double {
        guard columnCount > 0 else { return 0 }
        return columnCount >= 4 ? 128 : 112
    }

    /// Minimum total table width required before horizontal scrolling kicks in.
    public static func tableMinimumWidth(columnCount: Int) -> Double {
        guard columnCount > 0 else { return 0 }
        return Double(columnCount) * tableColumnMinimumWidth(columnCount: columnCount)
    }

    /// The narrowest a table column holding pictures gets before the table shows its rows as cards instead.
    public static let tableImageColumnMinimumWidth: Double = 200

    /// Whether a table with pictures shows each row as a card of labeled cells, one under the other, because its
    /// columns would squeeze the pictures below a readable size, as on an iPhone. Text tables keep their columns.
    public static func tableStacksRows(columnCount: Int, hasImages: Bool, availableWidth: Double) -> Bool {
        guard hasImages, columnCount > 1, availableWidth > 0 else { return false }
        return availableWidth / Double(columnCount) < tableImageColumnMinimumWidth
    }

    /// Whether a table needs horizontal scrolling inside `availableWidth`.
    public static func tableNeedsHorizontalScroll(columnCount: Int, availableWidth: Double) -> Bool {
        guard availableWidth > 0, columnCount > 0 else { return false }
        return tableMinimumWidth(columnCount: columnCount) > availableWidth + 1
    }
}
