import Foundation

/// A UTF-16 range to highlight inside a single text surface (prose view, code line, table cell, or request bubble).
public struct CodeFindRange: Hashable, Sendable {
    public let range: Range<Int>
    public let isActive: Bool

    public init(range: Range<Int>, isActive: Bool) {
        self.range = range
        self.isActive = isActive
    }
}

/// Text selection captured right before ⌘F opens the find bar so the query can be prefilled and focused on the
/// exact occurrence the member selected.
public struct CodeThreadFindSelection: Equatable, Sendable {
    public let text: String
    public let sourceMessageId: String?
    public let sourceSegmentId: Int?
    public let sourceUTF16Range: Range<Int>?

    public init(
        text: String,
        sourceMessageId: String? = nil,
        sourceSegmentId: Int? = nil,
        sourceUTF16Range: Range<Int>? = nil
    ) {
        self.text = text
        self.sourceMessageId = sourceMessageId
        self.sourceSegmentId = sourceSegmentId
        self.sourceUTF16Range = sourceUTF16Range
    }
}

/// One occurrence of a find query inside a visible conversation message (folded work logs are excluded).
public struct CodeThreadFindMatch: Hashable, Sendable, Identifiable {
    public enum Target: Hashable, Sendable {
        case userPrompt(utf16Range: Range<Int>)
        case systemNote(utf16Range: Range<Int>)
        case midTurnUserInput(blockId: String, utf16Range: Range<Int>)
        case markdownProse(
            quoteScope: [Int],
            segmentId: Int,
            blockId: Int,
            leafPath: [Int],
            utf16RangeInSegment: Range<Int>,
            utf16RangeInLeaf: Range<Int>
        )
        case markdownCode(
            quoteScope: [Int],
            blockId: Int,
            line: Int,
            utf16RangeInLine: Range<Int>,
            utf16RangeInCode: Range<Int>
        )
        case markdownTableCell(
            quoteScope: [Int],
            blockId: Int,
            row: Int,
            column: Int,
            textSegmentIndex: Int,
            utf16Range: Range<Int>
        )
        case markdownImageListItem(
            quoteScope: [Int],
            blockId: Int,
            textSegmentIndex: Int,
            utf16Range: Range<Int>
        )
    }

    public let messageId: String
    public let indexInMessage: Int
    public let target: Target

    public var id: String { "\(messageId)#\(indexInMessage)" }

    public init(messageId: String, indexInMessage: Int, target: Target) {
        self.messageId = messageId
        self.indexInMessage = indexInMessage
        self.target = target
    }

    /// ScrollView anchor ID targeting the most specific SwiftUI subview containing this match.
    public var scrollAnchorId: String {
        switch target {
        case .userPrompt:
            return CodeThreadFindAnchor.userPrompt(messageId: messageId)
        case .systemNote:
            return CodeThreadFindAnchor.systemNote(messageId: messageId)
        case .midTurnUserInput(let blockId, _):
            return CodeThreadFindAnchor.midTurnUserInput(messageId: messageId, blockId: blockId)
        case .markdownProse(let quoteScope, _, let blockId, let leafPath, _, _):
            return CodeThreadFindAnchor.markdownLeaf(messageId: messageId, quoteScope: quoteScope, blockId: blockId, leafPath: leafPath)
        case .markdownCode(let quoteScope, let blockId, let line, _, _):
            return CodeThreadFindAnchor.codeLine(messageId: messageId, quoteScope: quoteScope, blockId: blockId, line: line)
        case .markdownTableCell(let quoteScope, let blockId, let row, _, _, _):
            return CodeThreadFindAnchor.tableRow(messageId: messageId, quoteScope: quoteScope, blockId: blockId, row: row)
        case .markdownImageListItem(let quoteScope, let blockId, _, _):
            return CodeThreadFindAnchor.markdownBlock(messageId: messageId, quoteScope: quoteScope, blockId: blockId)
        }
    }

    /// Segment-level anchor ID for selectable prose views (`MorphSelectableMarkdownTextView`).
    public var proseSegmentAnchorId: String? {
        guard case .markdownProse(let quoteScope, let segmentId, _, _, _, _) = target else { return nil }
        return CodeThreadFindAnchor.proseSegment(messageId: messageId, quoteScope: quoteScope, segmentId: segmentId)
    }

    /// Block-level anchor ID for selectable code blocks (`MorphSelectableCodeTextView`).
    public var codeBlockAnchorId: String? {
        guard case .markdownCode(let quoteScope, let blockId, _, _, _) = target else { return nil }
        return CodeThreadFindAnchor.markdownBlock(messageId: messageId, quoteScope: quoteScope, blockId: blockId)
    }
}

/// Stable SwiftUI `.id(...)` identifiers shared between `CodeThreadFindMatch` and conversation views.
public enum CodeThreadFindAnchor {
    private static func scopeTag(_ quoteScope: [Int]) -> String {
        quoteScope.isEmpty ? "" : "q\(quoteScope.map(String.init).joined(separator: ".")):"
    }

    public static func userPrompt(messageId: String) -> String {
        "find-anchor:\(messageId):user"
    }

    public static func systemNote(messageId: String) -> String {
        "find-anchor:\(messageId):system"
    }

    public static func midTurnUserInput(messageId: String, blockId: String) -> String {
        "find-anchor:\(messageId):mid:\(blockId)"
    }

    public static func proseSegment(messageId: String, quoteScope: [Int] = [], segmentId: Int) -> String {
        "find-anchor:\(messageId):\(scopeTag(quoteScope))seg:\(segmentId)"
    }

    public static func markdownBlock(messageId: String, quoteScope: [Int] = [], blockId: Int) -> String {
        "find-anchor:\(messageId):\(scopeTag(quoteScope))blk:\(blockId)"
    }

    public static func markdownLeaf(messageId: String, quoteScope: [Int] = [], blockId: Int, leafPath: [Int]) -> String {
        if leafPath.isEmpty {
            return markdownBlock(messageId: messageId, quoteScope: quoteScope, blockId: blockId)
        }
        return "find-anchor:\(messageId):\(scopeTag(quoteScope))leaf:\(blockId):\(leafPath.map(String.init).joined(separator: "."))"
    }

    public static func codeLine(messageId: String, quoteScope: [Int] = [], blockId: Int, line: Int) -> String {
        "find-anchor:\(messageId):\(scopeTag(quoteScope))code:\(blockId):\(line)"
    }

    public static func tableRow(messageId: String, quoteScope: [Int] = [], blockId: Int, row: Int) -> String {
        "find-anchor:\(messageId):\(scopeTag(quoteScope))table:\(blockId):\(row)"
    }
}

/// Pre-indexed, immutable lookup buckets for a single message's find matches so stepping `⌘G`/`⇧⌘G`
/// swaps the active match in O(1) without rebuilding 9 dictionaries per message.
private final class CodeMessageFindBuckets: Sendable {
    struct ScopeIdKey: Hashable, Sendable {
        let scope: [Int]
        let id: Int
    }
    struct ProseLeafKey: Hashable, Sendable {
        let scope: [Int]
        let blockId: Int
        let leafPath: [Int]
    }
    struct CodeLineKey: Hashable, Sendable {
        let scope: [Int]
        let blockId: Int
        let line: Int
    }
    struct TableCellKey: Hashable, Sendable {
        let scope: [Int]
        let blockId: Int
        let row: Int
        let column: Int
        let textSegmentIndex: Int
    }
    struct ImageListKey: Hashable, Sendable {
        let scope: [Int]
        let blockId: Int
        let textSegmentIndex: Int
    }

    enum ActiveLocation: Sendable {
        case userPrompt(offset: Int)
        case systemNote(offset: Int)
        case midTurn(blockId: String, offset: Int)
        case prose(segKey: ScopeIdKey, segOffset: Int, leafKey: ProseLeafKey, leafOffset: Int)
        case code(blockKey: ScopeIdKey, blockOffset: Int, lineKey: CodeLineKey, lineOffset: Int)
        case tableCell(key: TableCellKey, offset: Int)
        case imageList(key: ImageListKey, offset: Int)
    }

    let userPrompt: [CodeFindRange]
    let systemNote: [CodeFindRange]
    let midTurn: [String: [CodeFindRange]]
    let proseSegment: [ScopeIdKey: [CodeFindRange]]
    let proseLeaf: [ProseLeafKey: [CodeFindRange]]
    let codeBlocks: [ScopeIdKey: [CodeFindRange]]
    let codeLines: [CodeLineKey: [CodeFindRange]]
    let tableCells: [TableCellKey: [CodeFindRange]]
    let imageListItems: [ImageListKey: [CodeFindRange]]
    let locationsByMatchIndex: [Int: ActiveLocation]

    init(matches: [CodeThreadFindMatch]) {
        var userPrompt: [CodeFindRange] = []
        var systemNote: [CodeFindRange] = []
        var midTurn: [String: [CodeFindRange]] = [:]
        var proseSeg: [ScopeIdKey: [CodeFindRange]] = [:]
        var proseLeaf: [ProseLeafKey: [CodeFindRange]] = [:]
        var codeBlk: [ScopeIdKey: [CodeFindRange]] = [:]
        var codeLine: [CodeLineKey: [CodeFindRange]] = [:]
        var tableCell: [TableCellKey: [CodeFindRange]] = [:]
        var imageItem: [ImageListKey: [CodeFindRange]] = [:]
        var locations: [Int: ActiveLocation] = [:]
        locations.reserveCapacity(matches.count)

        for match in matches {
            switch match.target {
            case .userPrompt(let range):
                let offset = userPrompt.count
                userPrompt.append(CodeFindRange(range: range, isActive: false))
                locations[match.indexInMessage] = .userPrompt(offset: offset)
            case .systemNote(let range):
                let offset = systemNote.count
                systemNote.append(CodeFindRange(range: range, isActive: false))
                locations[match.indexInMessage] = .systemNote(offset: offset)
            case .midTurnUserInput(let blockId, let range):
                let offset = midTurn[blockId]?.count ?? 0
                midTurn[blockId, default: []].append(CodeFindRange(range: range, isActive: false))
                locations[match.indexInMessage] = .midTurn(blockId: blockId, offset: offset)
            case .markdownProse(let scope, let segId, let blockId, let leafPath, let segRange, let leafRange):
                let segKey = ScopeIdKey(scope: scope, id: segId)
                let leafKey = ProseLeafKey(scope: scope, blockId: blockId, leafPath: leafPath)
                let segOffset = proseSeg[segKey]?.count ?? 0
                let leafOffset = proseLeaf[leafKey]?.count ?? 0
                proseSeg[segKey, default: []].append(CodeFindRange(range: segRange, isActive: false))
                proseLeaf[leafKey, default: []].append(CodeFindRange(range: leafRange, isActive: false))
                locations[match.indexInMessage] = .prose(segKey: segKey, segOffset: segOffset, leafKey: leafKey, leafOffset: leafOffset)
            case .markdownCode(let scope, let blockId, let line, let rangeInLine, let rangeInCode):
                let blkKey = ScopeIdKey(scope: scope, id: blockId)
                let lineKey = CodeLineKey(scope: scope, blockId: blockId, line: line)
                let blkOffset = codeBlk[blkKey]?.count ?? 0
                let lineOffset = codeLine[lineKey]?.count ?? 0
                codeBlk[blkKey, default: []].append(CodeFindRange(range: rangeInCode, isActive: false))
                codeLine[lineKey, default: []].append(CodeFindRange(range: rangeInLine, isActive: false))
                locations[match.indexInMessage] = .code(blockKey: blkKey, blockOffset: blkOffset, lineKey: lineKey, lineOffset: lineOffset)
            case .markdownTableCell(let scope, let blockId, let row, let col, let segIdx, let range):
                let key = TableCellKey(scope: scope, blockId: blockId, row: row, column: col, textSegmentIndex: segIdx)
                let offset = tableCell[key]?.count ?? 0
                tableCell[key, default: []].append(CodeFindRange(range: range, isActive: false))
                locations[match.indexInMessage] = .tableCell(key: key, offset: offset)
            case .markdownImageListItem(let scope, let blockId, let segIdx, let range):
                let key = ImageListKey(scope: scope, blockId: blockId, textSegmentIndex: segIdx)
                let offset = imageItem[key]?.count ?? 0
                imageItem[key, default: []].append(CodeFindRange(range: range, isActive: false))
                locations[match.indexInMessage] = .imageList(key: key, offset: offset)
            }
        }

        self.userPrompt = userPrompt
        self.systemNote = systemNote
        self.midTurn = midTurn
        self.proseSegment = proseSeg
        self.proseLeaf = proseLeaf
        self.codeBlocks = codeBlk
        self.codeLines = codeLine
        self.tableCells = tableCell
        self.imageListItems = imageItem
        self.locationsByMatchIndex = locations
    }
}

/// Per-message find state passed into a single message row. `nil` for messages without matches so untouched rows
/// keep full `Equatable` stability while typing or stepping through matches.
public struct CodeMessageFindState: Equatable, Sendable {
    public let messageId: String
    public let query: String
    public let matches: [CodeThreadFindMatch]
    public let activeMatchIndexInMessage: Int?
    public let focusToken: Int
    public let alwaysCenter: Bool

    private let buckets: CodeMessageFindBuckets
    private let activeLocation: CodeMessageFindBuckets.ActiveLocation?

    public init(
        messageId: String,
        query: String,
        matches: [CodeThreadFindMatch],
        activeMatchIndexInMessage: Int?,
        focusToken: Int,
        alwaysCenter: Bool = true
    ) {
        let built = CodeMessageFindBuckets(matches: matches)
        self.init(
            messageId: messageId,
            query: query,
            matches: matches,
            activeMatchIndexInMessage: activeMatchIndexInMessage,
            focusToken: focusToken,
            alwaysCenter: alwaysCenter,
            buckets: built
        )
    }

    fileprivate init(
        messageId: String,
        query: String,
        matches: [CodeThreadFindMatch],
        activeMatchIndexInMessage: Int?,
        focusToken: Int,
        alwaysCenter: Bool,
        buckets: CodeMessageFindBuckets
    ) {
        self.messageId = messageId
        self.query = query
        self.matches = matches
        self.activeMatchIndexInMessage = activeMatchIndexInMessage
        self.focusToken = focusToken
        self.alwaysCenter = alwaysCenter
        self.buckets = buckets
        self.activeLocation = activeMatchIndexInMessage.flatMap { buckets.locationsByMatchIndex[$0] }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.messageId == rhs.messageId
            && lhs.query == rhs.query
            && lhs.activeMatchIndexInMessage == rhs.activeMatchIndexInMessage
            && lhs.focusToken == rhs.focusToken
            && lhs.alwaysCenter == rhs.alwaysCenter
            && lhs.matches == rhs.matches
    }

    @inline(__always)
    private static func activating(_ base: [CodeFindRange], at offset: Int) -> [CodeFindRange] {
        guard offset >= 0 && offset < base.count else { return base }
        var copy = base
        copy[offset] = CodeFindRange(range: copy[offset].range, isActive: true)
        return copy
    }

    public var userPromptRanges: [CodeFindRange] {
        if case .userPrompt(let offset) = activeLocation {
            return Self.activating(buckets.userPrompt, at: offset)
        }
        return buckets.userPrompt
    }

    public var systemNoteRanges: [CodeFindRange] {
        if case .systemNote(let offset) = activeLocation {
            return Self.activating(buckets.systemNote, at: offset)
        }
        return buckets.systemNote
    }

    public func midTurnUserInputRanges(blockId: String) -> [CodeFindRange] {
        guard let base = buckets.midTurn[blockId] else { return [] }
        if case .midTurn(let activeId, let offset) = activeLocation, activeId == blockId {
            return Self.activating(base, at: offset)
        }
        return base
    }

    public func proseSegmentRanges(segmentId: Int, quoteScope: [Int] = []) -> [CodeFindRange] {
        let key = CodeMessageFindBuckets.ScopeIdKey(scope: quoteScope, id: segmentId)
        guard let base = buckets.proseSegment[key] else { return [] }
        if case .prose(let activeKey, let offset, _, _) = activeLocation, activeKey == key {
            return Self.activating(base, at: offset)
        }
        return base
    }

    public func proseLeafRanges(blockId: Int, leafPath: [Int], quoteScope: [Int] = []) -> [CodeFindRange] {
        let key = CodeMessageFindBuckets.ProseLeafKey(scope: quoteScope, blockId: blockId, leafPath: leafPath)
        guard let base = buckets.proseLeaf[key] else { return [] }
        if case .prose(_, _, let activeKey, let offset) = activeLocation, activeKey == key {
            return Self.activating(base, at: offset)
        }
        return base
    }

    public func hasCodeMatches(blockId: Int, quoteScope: [Int] = []) -> Bool {
        !(buckets.codeBlocks[CodeMessageFindBuckets.ScopeIdKey(scope: quoteScope, id: blockId)]?.isEmpty ?? true)
    }

    public func codeLineRanges(blockId: Int, line: Int, quoteScope: [Int] = []) -> [CodeFindRange] {
        let key = CodeMessageFindBuckets.CodeLineKey(scope: quoteScope, blockId: blockId, line: line)
        guard let base = buckets.codeLines[key] else { return [] }
        if case .code(_, _, let activeKey, let offset) = activeLocation, activeKey == key {
            return Self.activating(base, at: offset)
        }
        return base
    }

    /// Full-code-block UTF-16 match ranges (aligned with `\n`-joined tokenized lines) for selectable code views.
    public func codeBlockRanges(blockId: Int, quoteScope: [Int] = []) -> [CodeFindRange] {
        let key = CodeMessageFindBuckets.ScopeIdKey(scope: quoteScope, id: blockId)
        guard let base = buckets.codeBlocks[key] else { return [] }
        if case .code(let activeKey, let offset, _, _) = activeLocation, activeKey == key {
            return Self.activating(base, at: offset)
        }
        return base
    }

    public func tableCellRanges(blockId: Int, row: Int, column: Int, textSegmentIndex: Int, quoteScope: [Int] = []) -> [CodeFindRange] {
        let key = CodeMessageFindBuckets.TableCellKey(scope: quoteScope, blockId: blockId, row: row, column: column, textSegmentIndex: textSegmentIndex)
        guard let base = buckets.tableCells[key] else { return [] }
        if case .tableCell(let activeKey, let offset) = activeLocation, activeKey == key {
            return Self.activating(base, at: offset)
        }
        return base
    }

    public func imageListItemRanges(blockId: Int, textSegmentIndex: Int, quoteScope: [Int] = []) -> [CodeFindRange] {
        let key = CodeMessageFindBuckets.ImageListKey(scope: quoteScope, blockId: blockId, textSegmentIndex: textSegmentIndex)
        guard let base = buckets.imageListItems[key] else { return [] }
        if case .imageList(let activeKey, let offset) = activeLocation, activeKey == key {
            return Self.activating(base, at: offset)
        }
        return base
    }
}

/// Complete search result across a thread's visible messages.
public struct CodeThreadFindResult: Equatable, Sendable {
    public static let empty = CodeThreadFindResult(query: "", matches: [], matchesByMessageId: [:])

    public let query: String
    public let matches: [CodeThreadFindMatch]
    public let matchesByMessageId: [String: [CodeThreadFindMatch]]
    private let bucketsByMessageId: [String: CodeMessageFindBuckets]

    public init(
        query: String,
        matches: [CodeThreadFindMatch],
        matchesByMessageId: [String: [CodeThreadFindMatch]]
    ) {
        self.query = query
        self.matches = matches
        self.matchesByMessageId = matchesByMessageId
        var buckets: [String: CodeMessageFindBuckets] = [:]
        buckets.reserveCapacity(matchesByMessageId.count)
        for (messageId, messageMatches) in matchesByMessageId where !messageMatches.isEmpty {
            buckets[messageId] = CodeMessageFindBuckets(matches: messageMatches)
        }
        self.bucketsByMessageId = buckets
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.query == rhs.query
            && lhs.matches == rhs.matches
            && lhs.matchesByMessageId == rhs.matchesByMessageId
    }

    public func stateForMessage(
        _ messageId: String,
        activeMatch: CodeThreadFindMatch?,
        focusToken: Int,
        alwaysCenter: Bool = true
    ) -> CodeMessageFindState? {
        guard let messageMatches = matchesByMessageId[messageId],
              !messageMatches.isEmpty,
              let buckets = bucketsByMessageId[messageId] else {
            return nil
        }
        let activeLocalIndex: Int? = (activeMatch?.messageId == messageId) ? activeMatch?.indexInMessage : nil
        return CodeMessageFindState(
            messageId: messageId,
            query: query,
            matches: messageMatches,
            activeMatchIndexInMessage: activeLocalIndex,
            focusToken: activeLocalIndex != nil ? focusToken : 0,
            alwaysCenter: alwaysCenter,
            buckets: buckets
        )
    }
}

/// Controls which match `CodeThreadFind.initialMatchIndex` selects when no explicit text selection is active.
public enum MatchSelectionOrder: Equatable, Hashable, Sendable {
    /// Start at the top-most match (`0`), suited for top-to-bottom document readers such as Space.
    case first
    /// Start at the bottom-most match (`matches.count - 1`), suited for chat/code conversations.
    case last
}

/// Pure occurrence-level Find engine for Morph Code conversations and Space documents.
/// Searches visible user prompts, system notes, mid-turn user inputs, and assistant/Space Markdown
/// (prose, code blocks, and tables) while intentionally excluding folded work logs (`CodeWorkedRow`).
public enum CodeThreadFind {
    public typealias MatchSelectionOrder = MorphCore.MatchSelectionOrder

    /// Maximum length copied into the single-line find input from a text selection.
    public static let maxSelectionQueryLength = 240

    public static func normalizeQuery(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Normalizes a selected text snippet for the single-line find bar input:
    /// converts line separators, takes the first non-empty line, trims surrounding whitespace, and caps length.
    public static func normalizeSelectionForFind(_ raw: String) -> String? {
        let normalizedNewlines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
        for line in normalizedNewlines.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if trimmed.count > maxSelectionQueryLength {
                    return String(trimmed.prefix(maxSelectionQueryLength))
                }
                return trimmed
            }
        }
        return nil
    }

    /// Steps the current match index forward or backward with wrap-around.
    public static func stepMatchIndex(current: Int, count: Int, delta: Int) -> Int {
        guard count > 0 else { return 0 }
        let clamped = min(max(0, current), count - 1)
        let shifted = (clamped + delta) % count
        return shifted >= 0 ? shifted : shifted + count
    }

    /// Chooses the initial match index when a search begins.
    /// If the find bar was opened from a known prose selection, locks onto that exact match so the viewport stays put;
    /// otherwise starts at the first or latest match according to `selectionOrder` (defaulting to `.last` for conversations).
    public static func initialMatchIndex(
        in matches: [CodeThreadFindMatch],
        preferredSelection: CodeThreadFindSelection? = nil,
        selectionOrder: MatchSelectionOrder = .last
    ) -> Int {
        guard !matches.isEmpty else { return 0 }
        if let selection = preferredSelection, let sourceMessageId = selection.sourceMessageId {
            if let segId = selection.sourceSegmentId, let selRange = selection.sourceUTF16Range {
                if let exact = matches.firstIndex(where: { match in
                    guard match.messageId == sourceMessageId,
                          case .markdownProse(_, let mSegId, _, _, let mRange, _) = match.target,
                          mSegId == segId else { return false }
                    return rangesOverlap(mRange, selRange)
                }) {
                    return exact
                }
                // Closest match inside the same prose segment if trimmed selection shifted slightly.
                var bestIndex: Int?
                var bestDistance = Int.max
                for (idx, match) in matches.enumerated() where match.messageId == sourceMessageId {
                    if case .markdownProse(_, let mSegId, _, _, let mRange, _) = match.target, mSegId == segId {
                        let dist = abs(mRange.lowerBound - selRange.lowerBound)
                        if dist < bestDistance {
                            bestDistance = dist
                            bestIndex = idx
                        }
                    }
                }
                if let bestIndex {
                    return bestIndex
                }
            }
            if let inMessage = matches.firstIndex(where: { $0.messageId == sourceMessageId }) {
                return inMessage
            }
        }
        switch selectionOrder {
        case .first:
            return 0
        case .last:
            return matches.count - 1
        }
    }

    /// Searches all visible messages in chronological order (oldest first, matching screen order top-to-bottom).
    public static func search(messages: [CodeMessage], query rawQuery: String) -> CodeThreadFindResult {
        let query = normalizeQuery(rawQuery)
        guard !query.isEmpty else { return .empty }

        var allMatches: [CodeThreadFindMatch] = []
        var byMessage: [String: [CodeThreadFindMatch]] = [:]

        for msg in messages {
            let doc = CachedMessageDocument.shared.document(for: msg)
            let msgMatches = doc.findMatches(query: query)
            if !msgMatches.isEmpty {
                allMatches.append(contentsOf: msgMatches)
                byMessage[msg.id] = msgMatches
            }
        }

        return CodeThreadFindResult(query: query, matches: allMatches, matchesByMessageId: byMessage)
    }

    /// Searches a single Markdown string directly (used by Space ⌘F, unit tests, and Markdown renderers).
    /// Pass `skipDuplicateTitle` to match `SpaceDocReader`'s `MorphMarkdownText(..., skipDuplicateTitle: doc.title)`
    /// block/segment numbering 1:1.
    public static func searchMarkdown(
        _ markdown: String,
        messageId: String,
        query rawQuery: String,
        preserveLineBreaks: Bool = false,
        startIndex: Int = 0,
        skipDuplicateTitle: String? = nil,
        selectionOrder: MatchSelectionOrder = .last
    ) -> [CodeThreadFindMatch] {
        _ = selectionOrder
        let query = normalizeQuery(rawQuery)
        guard !query.isEmpty, !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let entries = CachedMarkdownDocument.shared.entries(
            for: markdown,
            preserveLineBreaks: preserveLineBreaks,
            skipDuplicateTitle: skipDuplicateTitle
        )
        var matches: [CodeThreadFindMatch] = []
        var nextIndex = startIndex
        for entry in entries {
            entry.appendMatches(query: query, messageId: messageId, nextIndex: &nextIndex, into: &matches)
        }
        return matches
    }

    /// Mirrors the exact UTF-16 string that `MorphSelectableMarkdownBuilder` produces for a prose segment,
    /// along with each leaf's UTF-16 offset so find highlights align 1:1 with `MorphMarkdownNSTextView`.
    public struct ProseLeaf: Equatable, Sendable {
        public let blockId: Int
        public let leafPath: [Int]
        public let text: String
        public let utf16OffsetInSegment: Int

        public init(blockId: Int, leafPath: [Int], text: String, utf16OffsetInSegment: Int) {
            self.blockId = blockId
            self.leafPath = leafPath
            self.text = text
            self.utf16OffsetInSegment = utf16OffsetInSegment
        }
    }

    public static func buildProseStorageMirror(
        blocks: [MorphMarkdownBlock],
        preserveLineBreaks: Bool = false
    ) -> (storageString: String, leaves: [ProseLeaf]) {
        var buffer = ""
        var utf16Cursor = 0
        var leaves: [ProseLeaf] = []

        func appendRaw(_ piece: String) {
            buffer.append(piece)
            utf16Cursor += piece.utf16.count
        }

        func appendParagraphPrefix(_ prefix: String, body rawBody: String, topBlockId: Int, leafPath: [Int]) {
            if utf16Cursor > 0 {
                appendRaw("\n")
            }
            if !prefix.isEmpty {
                appendRaw(prefix)
            }
            let visible = MorphMarkdownDocument.visibleInlineText(rawBody)
                .replacingOccurrences(of: "\n", with: "\u{2028}")
            let leafOffset = utf16Cursor
            appendRaw(visible)
            leaves.append(ProseLeaf(
                blockId: topBlockId,
                leafPath: leafPath,
                text: visible,
                utf16OffsetInSegment: leafOffset
            ))
        }

        func walk(_ blockList: [MorphMarkdownBlock], topBlockId: Int?, pathPrefix: [Int]) {
            for block in blockList {
                let rootId = topBlockId ?? block.id
                let currentPath = pathPrefix + [block.id]
                switch block {
                case .heading(_, _, let text), .paragraph(_, let text):
                    appendParagraphPrefix("", body: text, topBlockId: rootId, leafPath: currentPath)
                case .bullet(_, let depth, let text):
                    let marker = depth == 0 ? "•" : (depth == 1 ? "◦" : "–")
                    appendParagraphPrefix(marker + "\t", body: text, topBlockId: rootId, leafPath: currentPath)
                case .task(_, _, _, let text):
                    // `NSTextAttachment` inserts U+FFFC followed by a tab in `MorphSelectableMarkdownBuilder`.
                    appendParagraphPrefix("\u{FFFC}\t", body: text, topBlockId: rootId, leafPath: currentPath)
                case .numbered(_, _, let marker, let text):
                    appendParagraphPrefix(marker + "\t", body: text, topBlockId: rootId, leafPath: currentPath)
                case .quote(_, let text):
                    let nested = MorphMarkdownDocument.parse(text, skipDuplicateTitle: nil, preserveLineBreaks: preserveLineBreaks)
                    walk(nested, topBlockId: rootId, pathPrefix: currentPath)
                case .rule:
                    if utf16Cursor > 0 {
                        appendRaw("\n")
                    }
                    appendRaw("\u{200B}")
                case .code, .images, .table, .math:
                    break
                }
            }
        }

        walk(blocks, topBlockId: nil, pathPrefix: [])
        return (buffer, leaves)
    }

    /// Finds all non-overlapping case-insensitive UTF-16 match ranges of `query` inside `text`.
    public static func utf16MatchRanges(of query: String, in text: String) -> [Range<Int>] {
        guard !query.isEmpty, !text.isEmpty else { return [] }
        var ranges: [Range<Int>] = []
        var searchStart = text.startIndex
        let end = text.endIndex
        while searchStart < end,
              let found = text.range(of: query, options: [.caseInsensitive, .literal], range: searchStart..<end, locale: nil) {
            let ns = NSRange(found, in: text)
            if ns.length > 0 {
                ranges.append(ns.location..<(ns.location + ns.length))
            }
            if found.upperBound <= searchStart {
                searchStart = text.index(after: searchStart)
            } else {
                searchStart = found.upperBound
            }
        }
        return ranges
    }

    // MARK: - Internal extracted search entries & caching

    private enum SearchEntry: Sendable {
        case userPrompt(String)
        case systemNote(String)
        case midTurnUserInput(blockId: String, text: String)
        case proseLeaf(quoteScope: [Int], segmentId: Int, blockId: Int, leafPath: [Int], utf16OffsetInSegment: Int, text: String)
        case codeLine(quoteScope: [Int], blockId: Int, line: Int, utf16OffsetInCode: Int, text: String)
        case tableCell(quoteScope: [Int], blockId: Int, row: Int, column: Int, textSegmentIndex: Int, text: String)
        case imageListItem(quoteScope: [Int], blockId: Int, textSegmentIndex: Int, text: String)

        func appendMatches(
            query: String,
            messageId: String,
            nextIndex: inout Int,
            into out: inout [CodeThreadFindMatch]
        ) {
            switch self {
            case .userPrompt(let text):
                for range in CodeThreadFind.utf16MatchRanges(of: query, in: text) {
                    out.append(CodeThreadFindMatch(
                        messageId: messageId,
                        indexInMessage: nextIndex,
                        target: .userPrompt(utf16Range: range)
                    ))
                    nextIndex += 1
                }
            case .systemNote(let text):
                for range in CodeThreadFind.utf16MatchRanges(of: query, in: text) {
                    out.append(CodeThreadFindMatch(
                        messageId: messageId,
                        indexInMessage: nextIndex,
                        target: .systemNote(utf16Range: range)
                    ))
                    nextIndex += 1
                }
            case .midTurnUserInput(let blockId, let text):
                for range in CodeThreadFind.utf16MatchRanges(of: query, in: text) {
                    out.append(CodeThreadFindMatch(
                        messageId: messageId,
                        indexInMessage: nextIndex,
                        target: .midTurnUserInput(blockId: blockId, utf16Range: range)
                    ))
                    nextIndex += 1
                }
            case .proseLeaf(let quoteScope, let segmentId, let blockId, let leafPath, let offset, let text):
                for range in CodeThreadFind.utf16MatchRanges(of: query, in: text) {
                    out.append(CodeThreadFindMatch(
                        messageId: messageId,
                        indexInMessage: nextIndex,
                        target: .markdownProse(
                            quoteScope: quoteScope,
                            segmentId: segmentId,
                            blockId: blockId,
                            leafPath: leafPath,
                            utf16RangeInSegment: (offset + range.lowerBound)..<(offset + range.upperBound),
                            utf16RangeInLeaf: range
                        )
                    ))
                    nextIndex += 1
                }
            case .codeLine(let quoteScope, let blockId, let line, let offsetInCode, let text):
                for range in CodeThreadFind.utf16MatchRanges(of: query, in: text) {
                    out.append(CodeThreadFindMatch(
                        messageId: messageId,
                        indexInMessage: nextIndex,
                        target: .markdownCode(
                            quoteScope: quoteScope,
                            blockId: blockId,
                            line: line,
                            utf16RangeInLine: range,
                            utf16RangeInCode: (offsetInCode + range.lowerBound)..<(offsetInCode + range.upperBound)
                        )
                    ))
                    nextIndex += 1
                }
            case .tableCell(let quoteScope, let blockId, let row, let column, let segIdx, let text):
                for range in CodeThreadFind.utf16MatchRanges(of: query, in: text) {
                    out.append(CodeThreadFindMatch(
                        messageId: messageId,
                        indexInMessage: nextIndex,
                        target: .markdownTableCell(
                            quoteScope: quoteScope,
                            blockId: blockId,
                            row: row,
                            column: column,
                            textSegmentIndex: segIdx,
                            utf16Range: range
                        )
                    ))
                    nextIndex += 1
                }
            case .imageListItem(let quoteScope, let blockId, let segIdx, let text):
                for range in CodeThreadFind.utf16MatchRanges(of: query, in: text) {
                    out.append(CodeThreadFindMatch(
                        messageId: messageId,
                        indexInMessage: nextIndex,
                        target: .markdownImageListItem(
                            quoteScope: quoteScope,
                            blockId: blockId,
                            textSegmentIndex: segIdx,
                            utf16Range: range
                        )
                    ))
                    nextIndex += 1
                }
            }
        }
    }

    private struct ExtractedMessage: Sendable {
        let messageId: String
        let entries: [SearchEntry]

        func findMatches(query: String) -> [CodeThreadFindMatch] {
            guard !entries.isEmpty else { return [] }
            var matches: [CodeThreadFindMatch] = []
            var nextIndex = 0
            for entry in entries {
                entry.appendMatches(query: query, messageId: messageId, nextIndex: &nextIndex, into: &matches)
            }
            return matches
        }
    }

    private static func extractEntries(for message: CodeMessage) -> [SearchEntry] {
        switch message.role {
        case "user":
            guard !message.content.isEmpty else { return [] }
            return [.userPrompt(message.content)]
        case "system":
            guard !message.isCompactionMarker, !message.content.isEmpty else { return [] }
            return [.systemNote(message.content)]
        default:
            var entries: [SearchEntry] = []
            // Visible mid-turn user prompts live above the folded work log. Folded work log items are excluded.
            if let blocks = message.blocks {
                for block in blocks where block.kind == "user_input" && block.isUserInputShown {
                    if let content = block.content, !content.isEmpty {
                        entries.append(.midTurnUserInput(blockId: block.id, text: content))
                    }
                }
            }
            if !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                entries.append(contentsOf: extractMarkdownEntries(message.content, preserveLineBreaks: false))
            }
            return entries
        }
    }

    private static func extractMarkdownEntries(
        _ markdown: String,
        preserveLineBreaks: Bool,
        skipDuplicateTitle: String? = nil,
        quoteScope: [Int] = []
    ) -> [SearchEntry] {
        let blocks = MorphMarkdownDocument.parse(
            markdown,
            skipDuplicateTitle: skipDuplicateTitle,
            preserveLineBreaks: preserveLineBreaks
        )
        let segments = MorphMarkdownDocument.selectableSegments(blocks, preserveLineBreaks: preserveLineBreaks)
        var entries: [SearchEntry] = []

        for segment in segments {
            switch segment.content {
            case .text(let proseBlocks):
                let mirror = buildProseStorageMirror(blocks: proseBlocks, preserveLineBreaks: preserveLineBreaks)
                for leaf in mirror.leaves where !leaf.text.isEmpty {
                    entries.append(.proseLeaf(
                        quoteScope: quoteScope,
                        segmentId: segment.id,
                        blockId: leaf.blockId,
                        leafPath: leaf.leafPath,
                        utf16OffsetInSegment: leaf.utf16OffsetInSegment,
                        text: leaf.text
                    ))
                }
            case .block(let block):
                appendNonProseBlockEntries(block, preserveLineBreaks: preserveLineBreaks, quoteScope: quoteScope, into: &entries)
            }
        }
        return entries
    }

    private static func appendNonProseBlockEntries(
        _ block: MorphMarkdownBlock,
        preserveLineBreaks: Bool,
        quoteScope: [Int],
        into entries: inout [SearchEntry]
    ) {
        switch block {
        case .code(let blockId, let language, let text, let isClosed):
            // Closed Mermaid and math blocks render visually rather than as visible code lines.
            if isClosed,
               (MorphMarkdownLayout.isMermaidLanguage(language) || MorphMarkdownLayout.isMathLanguage(language)),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return
            }
            // Match `MorphSyntaxHighlighter.tokenize` line splitting exactly so 1-based line numbers align.
            var lines = text.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
            if lines.count > 1, lines.last == "" {
                lines.removeLast()
            }
            var offsetInCode = 0
            for (idx, lineText) in lines.enumerated() {
                if !lineText.isEmpty {
                    entries.append(.codeLine(
                        quoteScope: quoteScope,
                        blockId: blockId,
                        line: idx + 1,
                        utf16OffsetInCode: offsetInCode,
                        text: lineText
                    ))
                }
                offsetInCode += lineText.utf16.count + 1 // +1 for "\n"
            }

        case .table(let blockId, let headers, let rows):
            let columnCount = max(headers.count, rows.map(\.count).max() ?? 1)
            for col in 0..<columnCount {
                let rawCell = col < headers.count ? headers[col] : ""
                appendTableCellEntries(quoteScope: quoteScope, blockId: blockId, row: -1, column: col, raw: rawCell, into: &entries)
            }
            for (rowIdx, row) in rows.enumerated() {
                for col in 0..<columnCount {
                    let rawCell = col < row.count ? row[col] : ""
                    appendTableCellEntries(quoteScope: quoteScope, blockId: blockId, row: rowIdx, column: col, raw: rawCell, into: &entries)
                }
            }

        case .bullet(let blockId, _, let text), .task(let blockId, _, _, let text), .numbered(let blockId, _, _, let text):
            // Only reaches here when `cellHasImage(text)` is true.
            for (segIdx, seg) in MorphMarkdownDocument.splitEmbeddedImages(text).enumerated() where !seg.isImage {
                let visible = MorphMarkdownDocument.visibleInlineText(seg.value)
                if !visible.isEmpty {
                    entries.append(.imageListItem(quoteScope: quoteScope, blockId: blockId, textSegmentIndex: segIdx, text: visible))
                }
            }

        case .quote(let blockId, let text):
            // Quote containing a non-prose child block (e.g. code block or table inside a blockquote).
            entries.append(contentsOf: extractMarkdownEntries(
                text,
                preserveLineBreaks: preserveLineBreaks,
                skipDuplicateTitle: nil,
                quoteScope: quoteScope + [blockId]
            ))

        case .heading, .paragraph, .images, .rule, .math:
            break
        }
    }

    private static func appendTableCellEntries(
        quoteScope: [Int],
        blockId: Int,
        row: Int,
        column: Int,
        raw: String,
        into entries: inout [SearchEntry]
    ) {
        guard !raw.isEmpty else { return }
        if MorphMarkdownDocument.cellHasImage(raw) {
            for (segIdx, seg) in MorphMarkdownDocument.splitEmbeddedImages(raw).enumerated() where !seg.isImage {
                let visible = MorphMarkdownDocument.visibleInlineText(seg.value)
                if !visible.isEmpty {
                    entries.append(.tableCell(
                        quoteScope: quoteScope,
                        blockId: blockId,
                        row: row,
                        column: column,
                        textSegmentIndex: segIdx,
                        text: visible
                    ))
                }
            }
        } else {
            let visible = MorphMarkdownDocument.visibleInlineText(raw)
            if !visible.isEmpty {
                entries.append(.tableCell(
                    quoteScope: quoteScope,
                    blockId: blockId,
                    row: row,
                    column: column,
                    textSegmentIndex: 0,
                    text: visible
                ))
            }
        }
    }

    private static func rangesOverlap(_ lhs: Range<Int>, _ rhs: Range<Int>) -> Bool {
        lhs.lowerBound < rhs.upperBound && rhs.lowerBound < lhs.upperBound
    }

    /// Bounded LRU cache of extracted per-message search entries so keystrokes in the find bar never re-parse Markdown.
    private final class CachedMessageDocument: @unchecked Sendable {
        static let shared = CachedMessageDocument()

        private struct Key: Hashable {
            let messageId: String
            let role: String
            let contentUTF8Count: Int
            let contentDigest: UInt64
            let isCompaction: Bool
            let blocksCount: Int
            let midTurnDigest: UInt64
        }

        private struct Entry {
            let value: ExtractedMessage
            var lastUsed: UInt64
        }

        private let lock = NSLock()
        private var entries: [Key: Entry] = [:]
        private var tick: UInt64 = 0
        private let maxEntries = 512

        func document(for message: CodeMessage) -> ExtractedMessage {
            let blocksCount = message.blocks?.count ?? 0
            var midTurnHash: UInt64 = 0
            if let blocks = message.blocks, !blocks.isEmpty {
                var h = MorphCatalogSearch.fnv1a64OffsetBasis
                var hasShown = false
                for block in blocks where block.kind == "user_input" && block.isUserInputShown {
                    hasShown = true
                    h = MorphCatalogSearch.fnv1a64(block.id, seed: h)
                    h = MorphCatalogSearch.fnv1a64Combine(h, value: 0x1E)
                    if let content = block.content, !content.isEmpty {
                        h = MorphCatalogSearch.fnv1a64(content, seed: h)
                    }
                    h = MorphCatalogSearch.fnv1a64Combine(h, value: 0x1F)
                }
                midTurnHash = hasShown ? h : 0
            }

            let contentUTF8Count = message.content.utf8.count
            let contentDigest = contentUTF8Count > 0 ? MorphCatalogSearch.fnv1a64(message.content) : 0
            let key = Key(
                messageId: message.id,
                role: message.role,
                contentUTF8Count: contentUTF8Count,
                contentDigest: contentDigest,
                isCompaction: message.isCompactionMarker,
                blocksCount: blocksCount,
                midTurnDigest: midTurnHash
            )

            lock.lock()
            if var hit = entries[key] {
                tick &+= 1
                hit.lastUsed = tick
                entries[key] = hit
                lock.unlock()
                return hit.value
            }
            lock.unlock()

            let extracted = ExtractedMessage(messageId: message.id, entries: CodeThreadFind.extractEntries(for: message))
            lock.lock()
            if let existing = entries[key] {
                lock.unlock()
                return existing.value
            }
            if entries.count >= maxEntries {
                let oldest = entries.sorted { $0.value.lastUsed < $1.value.lastUsed }.prefix(maxEntries / 4)
                for (stale, _) in oldest {
                    entries.removeValue(forKey: stale)
                }
            }
            tick &+= 1
            entries[key] = Entry(value: extracted, lastUsed: tick)
            lock.unlock()
            return extracted
        }
    }

    /// Bounded LRU cache of extracted standalone Markdown search entries (e.g. Space documents and Staff replies during ⌘F typing).
    private final class CachedMarkdownDocument: @unchecked Sendable {
        static let shared = CachedMarkdownDocument()

        private struct Key: Hashable {
            let markdownUTF8Count: Int
            let markdownDigest: UInt64
            let preserveLineBreaks: Bool
            let skipDuplicateTitle: String?
        }

        private struct Entry {
            let value: [SearchEntry]
            var lastUsed: UInt64
        }

        private let lock = NSLock()
        private var storage: [Key: Entry] = [:]
        private var tick: UInt64 = 0
        private let maxEntries = 64

        func entries(
            for markdown: String,
            preserveLineBreaks: Bool,
            skipDuplicateTitle: String?
        ) -> [SearchEntry] {
            let utf8Count = markdown.utf8.count
            let key = Key(
                markdownUTF8Count: utf8Count,
                markdownDigest: utf8Count > 0 ? MorphCatalogSearch.fnv1a64(markdown) : 0,
                preserveLineBreaks: preserveLineBreaks,
                skipDuplicateTitle: skipDuplicateTitle
            )
            lock.lock()
            if var hit = storage[key] {
                tick &+= 1
                hit.lastUsed = tick
                storage[key] = hit
                lock.unlock()
                return hit.value
            }
            lock.unlock()

            let extracted = CodeThreadFind.extractMarkdownEntries(
                markdown,
                preserveLineBreaks: preserveLineBreaks,
                skipDuplicateTitle: skipDuplicateTitle
            )
            lock.lock()
            if let existing = storage[key] {
                lock.unlock()
                return existing.value
            }
            if storage.count >= maxEntries {
                let oldest = storage.sorted { $0.value.lastUsed < $1.value.lastUsed }.prefix(maxEntries / 4)
                for (stale, _) in oldest {
                    storage.removeValue(forKey: stale)
                }
            }
            tick &+= 1
            storage[key] = Entry(value: extracted, lastUsed: tick)
            lock.unlock()
            return extracted
        }
    }
}
