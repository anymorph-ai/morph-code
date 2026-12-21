import Foundation

public struct CodeTurnTrackerEntry: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let userMessageId: String
    public let replyMessageId: String?
    public let turnIndex: Int
    public let promptTitle: String
    public let replyPreview: String?
    public let isLive: Bool

    public init(
        id: String,
        userMessageId: String,
        replyMessageId: String?,
        turnIndex: Int,
        promptTitle: String,
        replyPreview: String?,
        isLive: Bool
    ) {
        self.id = id
        self.userMessageId = userMessageId
        self.replyMessageId = replyMessageId
        self.turnIndex = turnIndex
        self.promptTitle = promptTitle
        self.replyPreview = replyPreview
        self.isLive = isLive
    }
}

public struct CodeTurnTrackerLiveTurn: Equatable, Sendable {
    public let anchorId: String
    public let prompt: String
    public let imageCount: Int
    public let quoteText: String?
    public let replyText: String?

    public init(
        anchorId: String,
        prompt: String,
        imageCount: Int = 0,
        quoteText: String? = nil,
        replyText: String? = nil
    ) {
        self.anchorId = anchorId
        self.prompt = prompt
        self.imageCount = imageCount
        self.quoteText = quoteText
        self.replyText = replyText
    }
}

public struct CodeTurnSpan: Equatable, Sendable {
    public let turnIndex: Int
    public let minY: Double
    public let maxY: Double

    public init(turnIndex: Int, minY: Double, maxY: Double) {
        self.turnIndex = turnIndex
        self.minY = minY
        self.maxY = maxY
    }
}

public struct CodeTurnTrackerLayout: Equatable, Sendable {
    public let pitch: Double
    public let tickHeight: Double
    public let restingWidth: Double
    public let expandedWidth: Double
    public let contentHeight: Double
    public let requiresInternalScroll: Bool
    public let railLeadingInset: Double
}

public enum CodeTurnTracker {
    public static let minPaneWidth: Double = 520
    public static let defaultColumnWidth: Double = 760
    public static let restingTickWidth: Double = 10
    public static let expandedTickWidth: Double = 26
    public static let tickHeight: Double = 2
    public static let idealPitch: Double = 10
    public static let minPitch: Double = 5
    public static let waveRadius: Double = 3.5

    /// Groups loaded thread messages into user-turn entries (skipping system notes and hidden handoff copies).
    /// Pass `includeReplyPreviews: false` to defer Markdown reply-preview formatting until hover via `replyPreview(for:)`.
    public static func entries(
        from messages: [CodeMessage],
        hidingMessageId: String? = nil,
        liveTurn: CodeTurnTrackerLiveTurn? = nil,
        isRunning: Bool = false,
        imageFallback: String = "Image",
        includeReplyPreviews: Bool = true
    ) -> [CodeTurnTrackerEntry] {
        struct Draft {
            let id: String
            let userMessageId: String
            var replyMessageId: String?
            let promptTitle: String
            var replyPreview: String?
            var isLive: Bool
        }

        var drafts: [Draft] = []
        drafts.reserveCapacity(max(4, messages.count / 2 + 1))

        for msg in messages {
            if let hidingMessageId, msg.id == hidingMessageId {
                continue
            }
            switch msg.role {
            case "user":
                let imageCount = (msg.blocks ?? []).reduce(0) { count, block in
                    count + ((block.kind == "image" || block.artifactKind == "image") ? 1 : 0)
                }
                let title = formatPromptTitle(
                    content: msg.content,
                    quoteText: msg.quotes.first?.text,
                    imageCount: imageCount,
                    imageFallback: imageFallback
                )
                drafts.append(
                    Draft(
                        id: msg.id,
                        userMessageId: msg.id,
                        replyMessageId: nil,
                        promptTitle: title,
                        replyPreview: nil,
                        isLive: false
                    )
                )
            case "assistant":
                guard !drafts.isEmpty else { continue }
                let idx = drafts.count - 1
                if includeReplyPreviews {
                    let rawReply = rawAssistantText(from: msg)
                    let preview = rawReply.flatMap { formatReplyPreview($0) }
                    if drafts[idx].replyMessageId == nil || preview != nil {
                        drafts[idx].replyMessageId = msg.id
                        if let preview {
                            drafts[idx].replyPreview = preview
                        }
                    }
                } else {
                    if drafts[idx].replyMessageId == nil || hasAssistantText(from: msg) {
                        drafts[idx].replyMessageId = msg.id
                    }
                }
            default:
                continue
            }
        }

        if let liveTurn {
            let title = formatPromptTitle(
                content: liveTurn.prompt,
                quoteText: liveTurn.quoteText,
                imageCount: liveTurn.imageCount,
                imageFallback: imageFallback
            )
            drafts.append(
                Draft(
                    id: liveTurn.anchorId,
                    userMessageId: liveTurn.anchorId,
                    replyMessageId: nil,
                    promptTitle: title,
                    replyPreview: includeReplyPreviews ? liveTurn.replyText.flatMap { formatReplyPreview($0) } : nil,
                    isLive: true
                )
            )
        } else if isRunning, let lastIdx = drafts.indices.last, drafts[lastIdx].replyMessageId == nil {
            drafts[lastIdx].isLive = true
        }

        return drafts.enumerated().map { index, draft in
            CodeTurnTrackerEntry(
                id: draft.id,
                userMessageId: draft.userMessageId,
                replyMessageId: draft.replyMessageId,
                turnIndex: index,
                promptTitle: draft.promptTitle,
                replyPreview: draft.replyPreview,
                isLive: draft.isLive
            )
        }
    }

    /// Formats a lazy hover reply preview for a single assistant message on demand.
    public static func replyPreview(for message: CodeMessage, maxCharacters: Int = 260) -> String? {
        rawAssistantText(from: message).flatMap { formatReplyPreview($0, maxCharacters: maxCharacters) }
    }

    public static func formatPromptTitle(
        content: String,
        quoteText: String? = nil,
        imageCount: Int = 0,
        imageFallback: String = "Image",
        maxCharacters: Int = 160
    ) -> String {
        let primary = collapseInlineWhitespace(stripLeadingBlockMarkers(content))
        if !primary.isEmpty {
            return truncateCleanly(primary, maxCharacters: maxCharacters, balanceInlineMarkdown: false)
        }
        if let quoteText {
            let cleanedQuote = collapseInlineWhitespace(quoteText)
            if !cleanedQuote.isEmpty {
                return truncateCleanly(cleanedQuote, maxCharacters: maxCharacters, balanceInlineMarkdown: false)
            }
        }
        if imageCount > 0 {
            return imageFallback
        }
        return ""
    }

    /// Cleans block-level markdown into a readable 2-3 paragraph preview while preserving simple inline emphasis.
    public static func formatReplyPreview(_ raw: String, maxCharacters: Int = 260) -> String? {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }

        let lines = normalized.components(separatedBy: "\n")
        var paragraphs: [String] = []
        var currentLines: [String] = []
        var inCodeFence = false
        var firstCodeLine: String?

        func flushParagraph() {
            guard !currentLines.isEmpty else { return }
            let joined = collapseInlineWhitespace(currentLines.joined(separator: " "))
            if !joined.isEmpty {
                paragraphs.append(joined)
            }
            currentLines.removeAll(keepingCapacity: true)
        }

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                if !inCodeFence {
                    flushParagraph()
                }
                inCodeFence.toggle()
                continue
            }
            if inCodeFence {
                if firstCodeLine == nil, !trimmed.isEmpty {
                    firstCodeLine = trimmed
                }
                continue
            }
            if trimmed.isEmpty {
                flushParagraph()
                if paragraphs.count >= 3 { break }
                continue
            }
            if isHorizontalRule(trimmed) || isMarkdownTableSeparator(trimmed) {
                flushParagraph()
                continue
            }
            let cleaned = cleanMarkdownLine(trimmed)
            if !cleaned.isEmpty {
                currentLines.append(cleaned)
            }
        }
        flushParagraph()

        if paragraphs.isEmpty {
            guard let code = firstCodeLine else { return nil }
            let snippet = truncateCleanly(code, maxCharacters: max(20, maxCharacters - 2), balanceInlineMarkdown: false)
            return "`\(snippet)`"
        }

        let joined = paragraphs.prefix(3).joined(separator: "\n\n")
        return truncateCleanly(joined, maxCharacters: maxCharacters, balanceInlineMarkdown: true)
    }

    /// Computes fisheye wave width for tick `index` given continuous `hoverPosition`.
    public static func tickWidth(
        index: Int,
        hoverPosition: Double?,
        baseWidth: Double = restingTickWidth,
        maxWidth: Double = expandedTickWidth,
        radius: Double = waveRadius
    ) -> Double {
        guard let hoverPosition, radius > 0 else { return baseWidth }
        let delta = abs(Double(index) - hoverPosition)
        guard delta < radius else { return baseWidth }
        let cosine = 0.5 * (1.0 + cos(.pi * delta / radius))
        let weight = pow(cosine, 1.3)
        return baseWidth + (maxWidth - baseWidth) * weight
    }

    /// Maps a local pointer Y coordinate inside the tick rail to a clamped item index and continuous wave position.
    public static func hoveredIndex(
        pointerY: Double,
        topPadding: Double,
        pitch: Double,
        itemCount: Int
    ) -> (index: Int, continuousPosition: Double)? {
        guard itemCount > 0, pitch > 0 else { return nil }
        let raw = (pointerY - topPadding - pitch * 0.5) / pitch
        let clamped = min(Double(itemCount - 1), max(0, raw))
        let idx = min(itemCount - 1, max(0, Int(clamped.rounded())))
        return (idx, clamped)
    }

    /// Returns indices of turns whose vertical spans intersect the visible viewport range.
    /// Uses O(log N) binary search on sorted spans and falls back gracefully to linear scan if spans are unsorted.
    public static func visibleTurnIndices(
        spans: [CodeTurnSpan],
        viewportMinY: Double,
        viewportMaxY: Double,
        edgeInset: Double = 16
    ) -> Set<Int> {
        guard !spans.isEmpty, viewportMaxY > viewportMinY else { return [] }
        let queryMin: Double
        let queryMax: Double
        if viewportMaxY - viewportMinY > edgeInset * 2 {
            queryMin = viewportMinY + edgeInset
            queryMax = viewportMaxY - edgeInset
        } else {
            queryMin = viewportMinY
            queryMax = viewportMaxY
        }

        if spans.count > 16 {
            if let fast = visibleTurnIndicesBinarySearch(
                spans: spans,
                queryMin: queryMin,
                queryMax: queryMax,
                center: (viewportMinY + viewportMaxY) * 0.5
            ) {
                return fast
            }
        }

        return visibleTurnIndicesLinear(
            spans: spans,
            queryMin: queryMin,
            queryMax: queryMax,
            center: (viewportMinY + viewportMaxY) * 0.5
        )
    }

    private static func visibleTurnIndicesBinarySearch(
        spans: [CodeTurnSpan],
        queryMin: Double,
        queryMax: Double,
        center: Double
    ) -> Set<Int>? {
        let count = spans.count
        let first = spans[0]
        let last = spans[count - 1]
        if first.minY > last.minY || first.maxY > last.maxY {
            return nil
        }

        // Find the first span index `lo` with `spans[lo].maxY > queryMin`, validating monotonicity along the probes.
        var lo = 0
        var hi = count
        while lo < hi {
            let mid = lo + ((hi - lo) >> 1)
            let midSpan = spans[mid]
            if mid > 0 {
                let prev = spans[mid - 1]
                if prev.minY > midSpan.minY || prev.maxY > midSpan.maxY {
                    return nil
                }
            }
            if mid + 1 < count {
                let next = spans[mid + 1]
                if midSpan.minY > next.minY || midSpan.maxY > next.maxY {
                    return nil
                }
            }
            if midSpan.maxY <= queryMin {
                lo = mid + 1
            } else {
                hi = mid
            }
        }

        if lo > 0 && spans[lo - 1].maxY > queryMin {
            return nil
        }
        // Spot-check midpoint of each side to catch rotated/shuffled arrays without scanning O(N).
        if lo > 1 {
            let probe = lo >> 1
            if spans[probe].minY < first.minY || spans[probe].maxY > spans[lo - 1].maxY {
                return nil
            }
        }
        if lo + 1 < count {
            let probe = lo + ((count - lo) >> 1)
            if spans[probe].minY < spans[lo].minY || spans[probe].maxY > last.maxY {
                return nil
            }
        }

        var visible = Set<Int>()
        var idx = lo
        while idx < count {
            let span = spans[idx]
            if idx > lo && (span.minY < spans[idx - 1].minY || span.maxY < spans[idx - 1].maxY) {
                return nil
            }
            if span.minY >= queryMax {
                break
            }
            if span.maxY > queryMin {
                visible.insert(span.turnIndex)
            }
            idx += 1
        }
        if !visible.isEmpty {
            return visible
        }

        // Viewport lies in a gap or outside all spans; nearest sorted span is `lo - 1` or `lo`.
        if lo == 0 {
            return [spans[0].turnIndex]
        }
        if lo >= count {
            return [spans[count - 1].turnIndex]
        }
        let prevSpan = spans[lo - 1]
        let nextSpan = spans[lo]
        if prevSpan.minY > nextSpan.minY || prevSpan.maxY > nextSpan.maxY {
            return nil
        }
        let dPrev = distanceToSpan(center, span: prevSpan)
        let dNext = distanceToSpan(center, span: nextSpan)
        return [dPrev <= dNext ? prevSpan.turnIndex : nextSpan.turnIndex]
    }

    private static func visibleTurnIndicesLinear(
        spans: [CodeTurnSpan],
        queryMin: Double,
        queryMax: Double,
        center: Double
    ) -> Set<Int> {
        var visible = Set<Int>()
        for span in spans {
            if span.maxY > queryMin && span.minY < queryMax {
                visible.insert(span.turnIndex)
            }
        }
        if !visible.isEmpty {
            return visible
        }

        if let nearest = spans.min(by: { lhs, rhs in
            distanceToSpan(center, span: lhs) < distanceToSpan(center, span: rhs)
        }) {
            return [nearest.turnIndex]
        }
        return []
    }

    /// Resolves rail visibility, leading gutter placement, and tick pitch for the current pane size.
    public static func layout(
        itemCount: Int,
        paneWidth: Double,
        availableHeight: Double,
        columnWidth: Double = defaultColumnWidth
    ) -> CodeTurnTrackerLayout? {
        guard itemCount > 0, paneWidth >= minPaneWidth, availableHeight >= 120 else {
            return nil
        }
        let gutter = max(28.0, (paneWidth - columnWidth) * 0.5)
        let leadingInset: Double = gutter >= 44.0 ? 14.0 : 8.0
        let maxRailHeight = max(80.0, availableHeight * 0.72)
        let idealTotal = Double(itemCount) * idealPitch
        let minTotal = Double(itemCount) * minPitch

        let pitch: Double
        let contentHeight: Double
        let requiresScroll: Bool
        if idealTotal <= maxRailHeight {
            pitch = idealPitch
            contentHeight = idealTotal
            requiresScroll = false
        } else if minTotal <= maxRailHeight {
            pitch = maxRailHeight / Double(itemCount)
            contentHeight = maxRailHeight
            requiresScroll = false
        } else {
            pitch = minPitch
            contentHeight = minTotal
            requiresScroll = true
        }

        return CodeTurnTrackerLayout(
            pitch: pitch,
            tickHeight: tickHeight,
            restingWidth: restingTickWidth,
            expandedWidth: expandedTickWidth,
            contentHeight: contentHeight,
            requiresInternalScroll: requiresScroll,
            railLeadingInset: leadingInset
        )
    }

    /// Computes vertical origin of the floating preview card aligned to `tickCenterY` and clamped inside safe bounds.
    public static func popoverOriginY(
        tickCenterY: Double,
        cardHeight: Double,
        containerHeight: Double,
        topInset: Double,
        bottomInset: Double
    ) -> Double {
        let minOrigin = topInset
        let maxOrigin = max(minOrigin, containerHeight - bottomInset - cardHeight)
        let preferred = tickCenterY - cardHeight * 0.42
        return min(maxOrigin, max(minOrigin, preferred))
    }

    // MARK: - Private Helpers

    /// Extracts the raw assistant prose text for a message (used to lazily build hover reply previews).
    public static func rawAssistantText(from msg: CodeMessage) -> String? {
        if msg.content.hasNonWhitespaceContent {
            return msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let blocks = msg.blocks else { return nil }
        let textParts = blocks.compactMap { block -> String? in
            guard block.kind == "text", let text = block.content, text.hasNonWhitespaceContent else { return nil }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !textParts.isEmpty else { return nil }
        return textParts.joined(separator: "\n\n")
    }

    private static func hasAssistantText(from msg: CodeMessage) -> Bool {
        if msg.content.hasNonWhitespaceContent { return true }
        guard let blocks = msg.blocks else { return false }
        return blocks.contains { $0.kind == "text" && ($0.content?.hasNonWhitespaceContent ?? false) }
    }

    private static func distanceToSpan(_ y: Double, span: CodeTurnSpan) -> Double {
        if y < span.minY { return span.minY - y }
        if y > span.maxY { return y - span.maxY }
        return 0
    }

    private static func collapseInlineWhitespace(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func stripLeadingBlockMarkers(_ line: String) -> String {
        var s = line.trimmingCharacters(in: .whitespaces)
        while s.hasPrefix(">") {
            s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        if s.hasPrefix("#") {
            let hashes = s.prefix { $0 == "#" }
            if hashes.count <= 6 {
                let after = s.dropFirst(hashes.count)
                if after.first == " " || after.first == "\t" {
                    s = after.trimmingCharacters(in: .whitespaces)
                }
            }
        }
        for prefix in ["- ", "* ", "+ ", "• "] {
            if s.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        if let dotIdx = s.firstIndex(of: "."), dotIdx != s.startIndex {
            let digits = s[..<dotIdx]
            let afterDot = s.index(after: dotIdx)
            if digits.count <= 3, digits.allSatisfy(\.isNumber), afterDot < s.endIndex, s[afterDot] == " " {
                s = String(s[s.index(after: afterDot)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return s
    }

    private static func cleanMarkdownLine(_ trimmedLine: String) -> String {
        var s = stripLeadingBlockMarkers(trimmedLine)
        if s.hasPrefix("|"), s.hasSuffix("|") {
            let cells = s.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            s = cells.joined(separator: " · ")
        }
        s = replaceMarkdownImagesAndLinks(in: s)
        return collapseInlineWhitespace(s)
    }

    private static func replaceMarkdownImagesAndLinks(in text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var i = text.startIndex

        while i < text.endIndex {
            let isImage = text[i] == "!"
            let bracketStart: String.Index
            if isImage {
                let next = text.index(after: i)
                if next < text.endIndex, text[next] == "[" {
                    bracketStart = next
                } else {
                    result.append(text[i])
                    i = next
                    continue
                }
            } else if text[i] == "[" {
                bracketStart = i
            } else {
                result.append(text[i])
                i = text.index(after: i)
                continue
            }

            let labelStart = text.index(after: bracketStart)
            if let bracketEnd = text[labelStart...].firstIndex(of: "]") {
                let parenStart = text.index(after: bracketEnd)
                if parenStart < text.endIndex, text[parenStart] == "(",
                   let parenEnd = text[text.index(after: parenStart)...].firstIndex(of: ")") {
                    let label = String(text[labelStart..<bracketEnd])
                    if !label.isEmpty {
                        result.append(label)
                    }
                    i = text.index(after: parenEnd)
                    continue
                }
            }

            result.append(text[i])
            i = text.index(after: i)
        }
        return result
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        let stripped = trimmed.replacingOccurrences(of: " ", with: "")
        guard stripped.count >= 3 else { return false }
        return stripped.allSatisfy { $0 == "-" }
            || stripped.allSatisfy { $0 == "*" }
            || stripped.allSatisfy { $0 == "_" }
    }

    private static func isMarkdownTableSeparator(_ trimmed: String) -> Bool {
        guard trimmed.contains("-"), trimmed.contains("|") else { return false }
        let allowed = CharacterSet(charactersIn: "|-: ")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func truncateCleanly(
        _ text: String,
        maxCharacters: Int,
        balanceInlineMarkdown: Bool
    ) -> String {
        guard text.count > maxCharacters else { return text }
        let cutEnd = text.index(text.startIndex, offsetBy: max(1, maxCharacters - 1))
        var prefix = String(text[..<cutEnd])
        if let lastSpace = prefix.lastIndex(where: { $0 == " " || $0 == "\n" }),
           prefix.distance(from: prefix.startIndex, to: lastSpace) > maxCharacters / 2 {
            prefix = String(prefix[..<lastSpace])
        }
        prefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)

        if balanceInlineMarkdown {
            prefix = balanceDelimiter("**", in: prefix)
            prefix = balanceDelimiter("`", in: prefix)
        }
        return prefix + "…"
    }

    private static func balanceDelimiter(_ delimiter: String, in text: String) -> String {
        let occurrences = text.components(separatedBy: delimiter).count - 1
        guard occurrences % 2 != 0, let range = text.range(of: delimiter, options: .backwards) else {
            return text
        }
        var updated = text
        updated.removeSubrange(range)
        return updated.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
