import Foundation

/// Canonical draft-storage keys for the Morph Code composer.
///
/// The new-thread compose screen shares a single draft across all projects
/// so text and image/file attachments survive switching projects or visiting
/// existing threads.
public enum CodeComposerDraftKey {
    public static let newThread = "new"

    public static func thread(_ threadId: String) -> String {
        "thread:\(threadId)"
    }

    public static func key(forSelectedThreadId threadId: String?) -> String {
        if let threadId, !threadId.isEmpty {
            return thread(threadId)
        }
        return newThread
    }
}

/// A `/` command token being typed at or around the caret in the composer.
/// Starts at the beginning of the text or immediately after whitespace, and runs to the next whitespace.
public struct CodeComposerSlashMatch: Equatable, Sendable {
    public let start: Int
    public let end: Int
    public let query: String
    public let usesUTF16Offsets: Bool

    public init(start: Int, end: Int, query: String, usesUTF16Offsets: Bool = false) {
        self.start = start
        self.end = end
        self.query = query
        self.usesUTF16Offsets = usesUTF16Offsets
    }

    /// O(1) slash-token detection around a UTF-16 caret position reported by `NSTextView` / `UITextView`.
    public static func active(in text: String, utf16Caret: Int) -> CodeComposerSlashMatch? {
        let utf16 = text.utf16
        let clamped = min(max(0, utf16Caret), utf16.count)
        let caretUTF16 = utf16.index(utf16.startIndex, offsetBy: clamped)
        let caretIdx: String.Index
        if let exact = caretUTF16.samePosition(in: text) {
            caretIdx = exact
        } else {
            var probe = caretUTF16
            while probe > utf16.startIndex && probe.samePosition(in: text) == nil {
                probe = utf16.index(before: probe)
            }
            caretIdx = probe.samePosition(in: text) ?? text.startIndex
        }
        return active(in: text, around: caretIdx, usesUTF16Offsets: true)
    }

    /// Detects an active slash token around a Character-offset caret position.
    public static func active(in text: String, caret: Int) -> CodeComposerSlashMatch? {
        let clamped = max(0, caret)
        let caretIdx = text.index(text.startIndex, offsetBy: clamped, limitedBy: text.endIndex) ?? text.endIndex
        return active(in: text, around: caretIdx, usesUTF16Offsets: false)
    }

    /// Detects an active slash token by diffing `old` and `new` directly on UTF-8 indices without allocating `[Character]`.
    public static func active(old: String, new: String) -> CodeComposerSlashMatch? {
        let caretIdx = caretIndex(old: old, new: new)
        return active(in: new, around: caretIdx, usesUTF16Offsets: true)
    }

    private static func caretIndex(old: String, new: String) -> String.Index {
        let oldUTF8 = old.utf8
        let newUTF8 = new.utf8
        var oStart = oldUTF8.startIndex
        var nStart = newUTF8.startIndex
        while oStart < oldUTF8.endIndex, nStart < newUTF8.endIndex, oldUTF8[oStart] == newUTF8[nStart] {
            oStart = oldUTF8.index(after: oStart)
            nStart = newUTF8.index(after: nStart)
        }
        var oEnd = oldUTF8.endIndex
        var nEnd = newUTF8.endIndex
        while oEnd > oStart, nEnd > nStart {
            let oPrev = oldUTF8.index(before: oEnd)
            let nPrev = newUTF8.index(before: nEnd)
            if oldUTF8[oPrev] != newUTF8[nPrev] { break }
            oEnd = oPrev
            nEnd = nPrev
        }
        if let exact = nEnd.samePosition(in: new) {
            return exact
        }
        var probe = nEnd
        while probe < newUTF8.endIndex && probe.samePosition(in: new) == nil {
            probe = newUTF8.index(after: probe)
        }
        return probe.samePosition(in: new) ?? new.endIndex
    }

    private static func active(in text: String, around caretIdx: String.Index, usesUTF16Offsets: Bool) -> CodeComposerSlashMatch? {
        var startIdx = caretIdx
        var backSteps = 0
        while startIdx > text.startIndex {
            let prev = text.index(before: startIdx)
            if text[prev].isWhitespace { break }
            startIdx = prev
            backSteps += 1
            if backSteps > 66 { return nil }
        }
        guard startIdx < text.endIndex, text[startIdx] == "/" else { return nil }
        var endIdx = caretIdx
        var forwardSteps = 0
        while endIdx < text.endIndex, !text[endIdx].isWhitespace {
            endIdx = text.index(after: endIdx)
            forwardSteps += 1
            if backSteps + forwardSteps > 66 { return nil }
        }
        let queryStart = text.index(after: startIdx)
        guard queryStart <= endIdx else { return nil }
        let querySlice = text[queryStart..<endIdx]
        guard querySlice.count <= 64 else { return nil }
        // Paths like `/Users/sy/file` or `C:\...` are never slash commands.
        guard !querySlice.contains("/"), !querySlice.contains("\\") else { return nil }
        let startOffset: Int
        let endOffset: Int
        if usesUTF16Offsets {
            startOffset = text.utf16.distance(from: text.utf16.startIndex, to: startIdx)
            endOffset = text.utf16.distance(from: text.utf16.startIndex, to: endIdx)
        } else {
            startOffset = text.distance(from: text.startIndex, to: startIdx)
            endOffset = text.distance(from: text.startIndex, to: endIdx)
        }
        return CodeComposerSlashMatch(
            start: startOffset,
            end: endOffset,
            query: querySlice.lowercased(),
            usesUTF16Offsets: usesUTF16Offsets
        )
    }

    /// Removes only this `/token` from `text`, preserving surrounding content and collapsing duplicate separator whitespace.
    public func removing(from text: String) -> String {
        let startIdx: String.Index?
        let endIdx: String.Index?
        if usesUTF16Offsets {
            let utf16 = text.utf16
            if start >= 0, end >= start, end <= utf16.count {
                startIdx = utf16.index(utf16.startIndex, offsetBy: start).samePosition(in: text)
                endIdx = utf16.index(utf16.startIndex, offsetBy: end).samePosition(in: text)
            } else {
                startIdx = nil
                endIdx = nil
            }
        } else {
            if start >= 0, end >= start {
                startIdx = text.index(text.startIndex, offsetBy: start, limitedBy: text.endIndex)
                endIdx = text.index(text.startIndex, offsetBy: end, limitedBy: text.endIndex)
            } else {
                startIdx = nil
                endIdx = nil
            }
        }
        guard let startIdx, let endIdx, startIdx <= endIdx else { return text }

        let beforeChar: Character? = startIdx > text.startIndex ? text[text.index(before: startIdx)] : nil
        let afterChar: Character? = endIdx < text.endIndex ? text[endIdx] : nil
        let hasLeadingBoundary = beforeChar == nil || beforeChar?.isNewline == true
        let hasLeadingHorizSpace = beforeChar.map { $0.isWhitespace && !$0.isNewline } ?? false
        let hasTrailingHorizSpace = afterChar.map { $0.isWhitespace && !$0.isNewline } ?? false
        let hasLeadingNewline = beforeChar?.isNewline == true
        let hasTrailingNewline = afterChar?.isNewline == true

        var removeEnd = endIdx
        if (hasLeadingBoundary || hasLeadingHorizSpace) && hasTrailingHorizSpace {
            removeEnd = text.index(after: endIdx)
        } else if hasLeadingNewline && hasTrailingNewline {
            removeEnd = text.index(after: endIdx)
        }
        var result = text
        result.removeSubrange(startIdx..<removeEnd)
        return result
    }
}

/// Quick Commands completes a single token at the start of text or immediately after whitespace.
public enum CodeComposerSlashInput: Equatable, Sendable {
    case none
    case query(String)
    case awaitingGoal

    public init(_ text: String) {
        self = .none
        if Self.isAwaitingGoal(text) {
            self = .awaitingGoal
            return
        }
        if let match = CodeComposerSlashMatch.active(in: text, caret: text.count) {
            self = .query(match.query)
        }
    }

    public static func isAwaitingGoal(_ text: String) -> Bool {
        let input = text.drop(while: \.isWhitespace)
        guard input.first == "/" else { return false }
        let body = input.dropFirst()
        let token = body.prefix(65).prefix(while: { !$0.isWhitespace })
        guard token.count <= 64, token.endIndex < body.endIndex else { return false }
        return token.lowercased() == "goal" && body[token.endIndex...].allSatisfy(\.isWhitespace)
    }
}

/// Prompts that Quick Commands inserts instead of a slash command line.
public enum CodeComposerSlashPrompt {
    public static var review: String {
        L("Please review the current changes. Inspect both the working tree `git diff` and all branch changes against the base branch, and list bugs, behavioral regressions, security issues, and missing tests in order of severity with file:line references.")
    }

    public static func skill(name: String, path: String) -> String {
        L("Read the %1$@ skill (`%2$@`) and follow its instructions for the following task: ", name, path)
    }
}

/// A Quick Commands selection that attaches as a chip while its arguments are written in the composer.
public enum CodeComposerChip: Equatable, Sendable {
    case goal
    case boost
    case swarm
    case teamwork
    case grillMe
    case learn
    case loop(interval: String)
    case review
    case skill(name: String, path: String)

    /// Stable deduplication key so selecting the same command or skill twice updates instead of duplicating.
    public var chipKey: String {
        switch self {
        case .goal: return "goal"
        case .boost: return "boost"
        case .swarm: return "swarm"
        case .teamwork: return "teamwork"
        case .grillMe: return "grill-me"
        case .learn: return "learn"
        case .loop: return "loop"
        case .review: return "review"
        case .skill(let name, _): return "skill:\(name.lowercased())"
        }
    }

    /// Leading slash token emitted when composing prompts, or `nil` for prose-only chips.
    public var slashPrefixToken: String? {
        switch self {
        case .goal: return "/goal"
        case .boost: return "/boost"
        case .swarm: return "/swarm"
        case .teamwork: return "/teamwork"
        case .grillMe: return "/grill-me"
        case .learn: return "/learn"
        case .loop(let interval): return "/loop \(interval)"
        case .review: return nil
        case .skill(let name, _):
            guard !name.isEmpty, !name.contains(where: \.isWhitespace) else { return nil }
            return "/\(name)"
        }
    }

    /// Some commands carry their whole instruction, so they can run as soon as they are selected.
    public var requiresBody: Bool {
        switch self {
        case .learn, .review: return false
        default: return true
        }
    }

    public func prompt(body: String) -> String {
        switch self {
        case .goal: return "/goal " + body
        case .boost: return "/boost " + body
        case .swarm: return "/swarm " + body
        case .teamwork: return "/teamwork " + body
        case .grillMe: return "/grill-me " + body
        case .learn: return "/learn " + body
        case .loop(let interval): return "/loop \(interval) " + body
        case .review:
            let base = CodeComposerSlashPrompt.review
            return body.isEmpty ? base : base + "\n\n" + body
        case .skill(let name, let path):
            if let token = slashPrefixToken {
                return "\(token) " + body
            }
            return CodeComposerSlashPrompt.skill(name: name, path: path) + body
        }
    }
}

/// The editor owns only the body. Draft storage, history and submission use the full prompt.
public struct CodeComposerInput: Equatable, Sendable {
    public var text: String
    public var chips: [CodeComposerChip]

    public var chip: CodeComposerChip? {
        get { chips.first }
        set { chips = newValue.map { [$0] } ?? [] }
    }

    public init(text: String = "", chips: [CodeComposerChip] = []) {
        self.text = text
        var deduped: [CodeComposerChip] = []
        var seen = Set<String>()
        for item in chips where seen.insert(item.chipKey).inserted {
            deduped.append(item)
        }
        self.chips = deduped
    }

    public init(text: String = "", chip: CodeComposerChip?) {
        self.init(text: text, chips: chip.map { [$0] } ?? [])
    }

    public mutating func addChip(_ chip: CodeComposerChip) {
        if let idx = chips.firstIndex(where: { $0.chipKey == chip.chipKey }) {
            chips[idx] = chip
        } else {
            chips.append(chip)
        }
    }

    public mutating func removeChip(_ chip: CodeComposerChip) {
        chips.removeAll { $0.chipKey == chip.chipKey }
    }

    /// Decode a completed selection or restored draft, never a partial edit in the text view.
    public init(prompt: String, skills: [CodeSkillItem] = []) {
        var remaining = prompt
        var parsedChips: [CodeComposerChip] = []
        var seen = Set<String>()

        while let (candidate, nextRemaining) = Self.peelLeadingChip(from: remaining, skills: skills) {
            if seen.insert(candidate.chipKey).inserted {
                parsedChips.append(candidate)
            }
            remaining = nextRemaining
            if case .review = candidate {
                break
            }
        }

        self.chips = parsedChips
        self.text = remaining
    }

    private static func peelLeadingChip(
        from prompt: String,
        skills: [CodeSkillItem]
    ) -> (CodeComposerChip, String)? {
        if let body = Self.body(after: "/goal", in: prompt),
           CodeComposerSlashInput.isAwaitingGoal(prompt) || CodeThreadGoal.parseSlashCommand(prompt)?.action == .set {
            return (.goal, body)
        }

        if let rest = Self.body(after: "/loop", in: prompt) {
            let boundary = rest.firstIndex(where: \.isWhitespace)
            let interval = boundary.map { String(rest[..<$0]) } ?? rest
            if CodeLoopCommand.isValidIntervalToken(interval) {
                let nextText: String
                if let boundary {
                    nextText = String(rest[rest.index(after: boundary)...])
                } else {
                    nextText = ""
                }
                return (.loop(interval: interval), nextText)
            }
        }

        let commands: [(String, CodeComposerChip)] = [
            ("/grill-me", .grillMe),
            ("/grillme", .grillMe),
            ("/learn", .learn),
            ("/boost", .boost),
            ("/swarm", .swarm),
            ("/teamwork", .teamwork),
        ]
        for (command, candidate) in commands {
            if let body = Self.body(after: command, in: prompt) {
                return (candidate, body)
            }
        }

        let review = CodeComposerSlashPrompt.review
        if prompt == review {
            return (.review, "")
        }
        if prompt.hasPrefix(review + "\n\n") {
            return (.review, String(prompt.dropFirst(review.count + 2)))
        }

        for skill in skills {
            let token = skill.slashToken
            if !token.isEmpty, !token.contains(where: \.isWhitespace),
               let body = Self.body(after: "/\(token.lowercased())", in: prompt) {
                return (.skill(name: token, path: skill.path), body)
            }
            if !skill.name.isEmpty, !skill.name.contains(where: \.isWhitespace),
               skill.name.lowercased() != token.lowercased(),
               let body = Self.body(after: "/\(skill.name.lowercased())", in: prompt) {
                return (.skill(name: token, path: skill.path), body)
            }
            let legacyPrefix = CodeComposerSlashPrompt.skill(name: skill.name, path: skill.path)
            if prompt.hasPrefix(legacyPrefix) {
                return (.skill(name: token.isEmpty ? skill.name : token, path: skill.path), String(prompt.dropFirst(legacyPrefix.count)))
            }
        }
        return nil
    }

    public var isMissingRequiredText: Bool {
        !chips.isEmpty && chips.allSatisfy(\.requiresBody) && !text.hasNonWhitespaceContent
    }

    public var hasSubmittableText: Bool {
        if chips.isEmpty {
            return text.hasNonWhitespaceContent
        }
        return !isMissingRequiredText
    }

    public var prompt: String {
        guard !chips.isEmpty else { return text }
        if chips.count == 1, let only = chips.first {
            return only.prompt(body: text)
        }
        var loopTokens: [String] = []
        var prefixTokens: [String] = []
        var hasReview = false
        var legacySkills: [(name: String, path: String)] = []

        for chip in chips {
            switch chip {
            case .loop(let interval):
                loopTokens.append("/loop \(interval)")
            case .review:
                hasReview = true
            case .skill(let name, let path):
                if let token = chip.slashPrefixToken {
                    prefixTokens.append(token)
                } else {
                    legacySkills.append((name, path))
                }
            default:
                if let token = chip.slashPrefixToken {
                    prefixTokens.append(token)
                }
            }
        }

        var body = text
        for legacy in legacySkills.reversed() {
            body = CodeComposerSlashPrompt.skill(name: legacy.name, path: legacy.path) + body
        }
        if hasReview {
            let reviewBase = CodeComposerSlashPrompt.review
            body = body.isEmpty ? reviewBase : reviewBase + "\n\n" + body
        }

        let allPrefixes = loopTokens + prefixTokens
        guard !allPrefixes.isEmpty else { return body }
        return allPrefixes.joined(separator: " ") + " " + body
    }

    public func prompt(inlining references: [CodeContextReference]) -> String {
        var input = self
        input.text = CodeContextReference.inlined(references, into: text)
        return input.prompt
    }

    private static func body(after command: String, in prompt: String) -> String? {
        let head = prompt.prefix(command.count)
        guard head.count == command.count, head.lowercased() == command else { return nil }
        let end = prompt.index(prompt.startIndex, offsetBy: command.count)
        guard end < prompt.endIndex, prompt[end].isWhitespace else { return nil }
        return String(prompt[prompt.index(after: end)...])
    }
}

/// Per-screen draft text, attachments, quoted passages, and unsent mid-turn model selection preserved across thread switches.
public struct CodeComposerDraft: Equatable, Sendable {
    public var text: String
    public var attachments: [CodeImageAttachment]
    public var quotes: [CodeQuote]
    /// True when any portion of this draft was entered via live voice dictation so the agent receives a brief ASR hint.
    public var voiceDictated: Bool
    /// Model picked in the composer while the thread's turn is running (not yet handed off or sent).
    public var pendingModel: String?
    /// Reasoning effort paired with `pendingModel`.
    public var pendingEffort: CodeReasoningEffort?

    public init(
        text: String = "",
        attachments: [CodeImageAttachment] = [],
        quotes: [CodeQuote] = [],
        voiceDictated: Bool = false,
        pendingModel: String? = nil,
        pendingEffort: CodeReasoningEffort? = nil
    ) {
        self.text = text
        self.attachments = attachments
        self.quotes = quotes
        self.voiceDictated = voiceDictated
        self.pendingModel = pendingModel
        self.pendingEffort = pendingEffort
    }

    public var isEmpty: Bool {
        !text.hasNonWhitespaceContent
            && attachments.isEmpty
            && quotes.isEmpty
            && pendingModel == nil
            && pendingEffort == nil
    }
}
