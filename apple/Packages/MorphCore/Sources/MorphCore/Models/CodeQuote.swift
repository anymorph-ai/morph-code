import Foundation

/// A passage of the conversation the member quoted to ask about it, sent with a request.
///
/// The daemon puts the passages in front of the request it hands the agent and stores them on the member's message
/// as `quote` blocks, so the message keeps the member's own words and the quotes show as cards above them.
public struct CodeQuote: Codable, Sendable, Identifiable, Equatable, Hashable {
    public let id: String
    public var text: String
    /// The message the passage came from, so its card can scroll back to it.
    public var sourceMessageId: String?
    /// Where the passage came from: `answer` or `note`.
    public var sourceKind: String?
    /// The turn block ID when the passage came from a specific note inside a turn's work log.
    public var sourceBlockId: String?
    /// The prose segment index inside the source Markdown view, when captured at selection time.
    public var sourceSegmentId: Int?
    /// UTF-16 start offset inside the source prose segment's text storage.
    public var sourceUtf16Start: Int?
    /// UTF-16 length inside the source prose segment's text storage.
    public var sourceUtf16Length: Int?

    public var sourceUTF16Range: Range<Int>? {
        guard let length = sourceUtf16Length, length > 0 else { return nil }
        let start = max(0, sourceUtf16Start ?? 0)
        return start..<(start + length)
    }

    public enum SourceKind {
        public static let answer = "answer"
        public static let note = "note"
    }

    /// The most passages one request carries, as the daemon keeps them.
    public static let maxCount = 20
    /// The longest passage in characters; a longer one is cut and ends in `…`, as the daemon cuts it.
    public static let maxCharacters = 8000

    public init(
        id: String = UUID().uuidString,
        text: String,
        sourceMessageId: String? = nil,
        sourceKind: String? = nil,
        sourceBlockId: String? = nil,
        sourceSegmentId: Int? = nil,
        sourceUtf16Start: Int? = nil,
        sourceUtf16Length: Int? = nil
    ) {
        self.id = id
        self.text = text
        self.sourceMessageId = sourceMessageId
        self.sourceKind = sourceKind
        self.sourceBlockId = sourceBlockId
        self.sourceSegmentId = sourceSegmentId
        self.sourceUtf16Start = sourceUtf16Start
        self.sourceUtf16Length = sourceUtf16Length
    }

    /// A quote block on a stored message, back as a quote the member can send again.
    public init?(block: CodeTurnBlock) {
        guard block.kind == "quote", let text = block.content else { return nil }
        let trimmed = Self.normalized(text)
        guard !trimmed.isEmpty else { return nil }
        self.init(
            id: block.id,
            text: trimmed,
            sourceMessageId: block.sourceMessageId,
            sourceKind: block.sourceKind,
            sourceBlockId: block.sourceBlockId,
            sourceSegmentId: block.sourceSegmentId,
            sourceUtf16Start: block.sourceUtf16Start,
            sourceUtf16Length: block.sourceUtf16Length
        )
    }

    /// The passage with line endings unified and surrounding blank space dropped.
    public static func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The passages a request sends, the way the daemon keeps them: trimmed, blank ones dropped, at most
    /// `maxCount`, each cut to `maxCharacters`.
    public static func sanitized(_ quotes: [CodeQuote]) -> [CodeQuote] {
        var kept: [CodeQuote] = []
        for quote in quotes {
            var text = normalized(quote.text)
            guard !text.isEmpty else { continue }
            if text.count > maxCharacters {
                text = String(text.prefix(maxCharacters)) + "…"
            }
            var copy = quote
            copy.text = text
            kept.append(copy)
            if kept.count == maxCount { break }
        }
        return kept
    }

    private final class DisplayCache: @unchecked Sendable {
        static let shared = DisplayCache()

        private struct Entry {
            let displayText: AttributedString
            var linkedDisplayText: AttributedString?
            let foldedPlain: String
            var lastUsed: UInt64
        }

        private let lock = NSLock()
        private var storage: [String: Entry] = [:]
        private var tick: UInt64 = 0
        private let maxEntries = 256

        func entry(for text: String) -> (displayText: AttributedString, foldedPlain: String) {
            lock.lock()
            if var hit = storage[text] {
                tick &+= 1
                hit.lastUsed = tick
                storage[text] = hit
                lock.unlock()
                return (hit.displayText, hit.foldedPlain)
            }
            lock.unlock()

            let lines = CodeQuote.displayLines(text)
            var out = AttributedString()
            var foldedParts: [String] = []
            foldedParts.reserveCapacity(lines.count)
            for (index, line) in lines.enumerated() {
                if index > 0 { out.append(AttributedString("\n")) }
                out.append(line)
                let trimmed = String(line.characters).trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    foldedParts.append(trimmed)
                }
            }
            let folded = foldedParts.joined(separator: " ")

            lock.lock()
            if storage.count >= maxEntries {
                let stale = storage.sorted { $0.value.lastUsed < $1.value.lastUsed }.prefix(maxEntries / 4).map(\.key)
                for key in stale { storage.removeValue(forKey: key) }
            }
            tick &+= 1
            storage[text] = Entry(displayText: out, linkedDisplayText: nil, foldedPlain: folded, lastUsed: tick)
            lock.unlock()
            return (out, folded)
        }

        func displayText(for text: String, linkFiles: Bool) -> AttributedString {
            guard linkFiles else {
                return entry(for: text).displayText
            }
            lock.lock()
            if var hit = storage[text], let linked = hit.linkedDisplayText {
                tick &+= 1
                hit.lastUsed = tick
                storage[text] = hit
                lock.unlock()
                return linked
            }
            lock.unlock()

            let base = entry(for: text).displayText
            let linked = MorphFileLink.applyingInlineCodeFileLinks(to: base)

            lock.lock()
            if var hit = storage[text] {
                tick &+= 1
                hit.linkedDisplayText = linked
                hit.lastUsed = tick
                storage[text] = hit
            }
            lock.unlock()
            return linked
        }
    }

    /// The passage on one line for a chip, as it reads rather than as it is written: Markdown marks dropped, line
    /// breaks folded into spaces, cut to `limit` characters.
    public func preview(limit: Int = 60) -> String {
        let folded = DisplayCache.shared.entry(for: text).foldedPlain
        guard folded.count > limit else { return folded }
        return String(folded.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The passage styled for reading: inline Markdown (code, bold, italic, links) applied, heading and block-quote
    /// marks dropped, list markers kept as written.
    public var displayText: AttributedString {
        DisplayCache.shared.entry(for: text).displayText
    }

    /// The passage styled for reading, optionally attaching `morph-file://` links to inline code file references
    /// (such as `` `src/foo.ts:42` ``) so they open in Morph's code reader alongside explicit Markdown file links.
    public func displayAttributedText(linkFiles: Bool) -> AttributedString {
        DisplayCache.shared.displayText(for: text, linkFiles: linkFiles)
    }

    private static func displayLines(_ text: String) -> [AttributedString] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { raw in
            var line = Substring(raw)
            // `> ` marks of a quote inside the passage, then `#` marks of a heading.
            while line.hasPrefix(">") {
                line = line.dropFirst().drop(while: { $0 == " " })
            }
            if line.hasPrefix("#") {
                let marks = line.prefix(while: { $0 == "#" })
                let rest = line.dropFirst(marks.count)
                if marks.count <= 6, rest.isEmpty || rest.hasPrefix(" ") {
                    line = rest.drop(while: { $0 == " " })
                }
            }
            let source = String(line)
            return MorphMarkdownLayout.parseInlineAttributedString(source) ?? AttributedString(source)
        }
    }

    /// The passage as a Markdown block quote.
    public var blockQuote: String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? ">" : "> " + $0 }
            .joined(separator: "\n")
    }

    /// The request with its quotes written in as Markdown block quotes, for a daemon that predates quotes and would
    /// otherwise drop them without a word.
    public static func inlined(_ quotes: [CodeQuote], into prompt: String) -> String {
        let quotes = sanitized(quotes)
        guard !quotes.isEmpty else { return prompt }
        let quoted = quotes.map(\.blockQuote).joined(separator: "\n\n")
        let request = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return request.isEmpty ? quoted : quoted + "\n\n" + request
    }

    /// The fields a request carries for the passage.
    public var wire: Wire {
        let validLength = (sourceUtf16Length ?? 0) > 0 ? sourceUtf16Length : nil
        return Wire(
            text: text,
            sourceMessageId: sourceMessageId,
            sourceKind: sourceKind,
            sourceBlockId: sourceBlockId,
            sourceSegmentId: validLength != nil ? sourceSegmentId : nil,
            sourceUtf16Start: validLength != nil ? sourceUtf16Start : nil,
            sourceUtf16Length: validLength
        )
    }

    /// `model.QuoteInput` on the daemon.
    public struct Wire: Codable, Sendable, Equatable {
        public let text: String
        public let sourceMessageId: String?
        public let sourceKind: String?
        public let sourceBlockId: String?
        public let sourceSegmentId: Int?
        public let sourceUtf16Start: Int?
        public let sourceUtf16Length: Int?

        public init(
            text: String,
            sourceMessageId: String? = nil,
            sourceKind: String? = nil,
            sourceBlockId: String? = nil,
            sourceSegmentId: Int? = nil,
            sourceUtf16Start: Int? = nil,
            sourceUtf16Length: Int? = nil
        ) {
            self.text = text
            self.sourceMessageId = sourceMessageId
            self.sourceKind = sourceKind
            self.sourceBlockId = sourceBlockId
            self.sourceSegmentId = sourceSegmentId
            self.sourceUtf16Start = sourceUtf16Start
            self.sourceUtf16Length = sourceUtf16Length
        }
    }
}

public extension CodeMessage {
    /// The passages the member quoted with this message, in the order they were sent.
    var quotes: [CodeQuote] {
        (blocks ?? []).compactMap(CodeQuote.init(block:))
    }
}

public extension CodeTurnBlock {
    /// The passages quoted with a message the member sent into a running turn.
    var quotedPassages: [CodeQuote] {
        (quotes ?? []).compactMap(CodeQuote.init(block:))
    }
}

// MARK: - Side Chat Quote Policy

/// Action segments shown in the floating selection bar beside highlighted prose.
public enum CodeQuoteBarSegment: Equatable, Hashable, Sendable {
    case quote
    case sideChat
}

/// Where a quoted passage sent to Side Chat should be added.
public enum CodeSideChatQuoteTarget: Equatable, Sendable {
    /// Append to the Side Chat tab currently visible in the right panel.
    case activeSideChatTab(tabId: String)
    /// Open the right panel on a fresh Side Chat tab and add the quote there.
    case newSideChat
}

/// Pure routing and eligibility rules for quoting selected text into a Side Chat.
public enum CodeSideChatQuotePolicy {
    /// Appends to the open Side Chat only while the right panel is visible and actively showing a Side Chat tab.
    /// When the panel is hidden, empty, or showing another tab (Changes, Files, Terminal, Browser, File), opens a
    /// fresh Side Chat instead.
    public static func resolveTarget(
        isInspectorPresented: Bool,
        activeTab: CodeInspectorTab?
    ) -> CodeSideChatQuoteTarget {
        guard isInspectorPresented,
              let activeTab,
              activeTab.kind == .sideChat else {
            return .newSideChat
        }
        return .activeSideChatTab(tabId: activeTab.id)
    }

    /// Main threads offer Ask in Side Chat; inside a Side Chat itself, Quote (⌘L) already targets that Side Chat.
    public static func supportsAskInSideChat(threadIsSideChat: Bool) -> Bool {
        !threadIsSideChat
    }

    /// Segments shown in the floating bar beside a prose selection.
    public static func floatingBarSegments(canQuote: Bool, canAskInSideChat: Bool) -> [CodeQuoteBarSegment] {
        var segments: [CodeQuoteBarSegment] = []
        if canQuote { segments.append(.quote) }
        if canAskInSideChat { segments.append(.sideChat) }
        return segments
    }

    /// Whether an existing unasked side chat is genuinely untouched and safe to reuse as a blank new side chat.
    public static func canReuseEmptyUnaskedSideChat(
        isUnasked: Bool,
        isRunning: Bool,
        hasMessages: Bool,
        hasDraft: Bool,
        matchesParentConfig: Bool
    ) -> Bool {
        isUnasked && !isRunning && !hasMessages && !hasDraft && matchesParentConfig
    }

    /// Resolves which thread holds a quoted message: the current thread first, falling back to its parent thread
    /// when clicking a quote card inside a Side Chat.
    public static func resolveJumpThreadId(
        currentThreadId: String,
        parentThreadId: String?,
        hasMessageInCurrent: Bool,
        hasMessageInParent: Bool
    ) -> String? {
        if hasMessageInCurrent {
            return currentThreadId
        }
        if let parentThreadId, hasMessageInParent {
            return parentThreadId
        }
        return nil
    }
}
