import Foundation

public enum CodeOverviewCardPresentation: Equatable, Sendable {
    case hidden
    /// Sits in a trailing slot beside the conversation without overlapping text or scrollbars.
    case inlineSide
    /// Floats as a dismissible overlay over the top-right corner of the conversation.
    case floatingOverlay

    public var isVisible: Bool {
        self != .hidden
    }
}

public struct CodeOverviewCardToggleResult: Equatable, Sendable {
    public let isHiddenForThread: Bool
    public let explicitlyShown: Bool
    public let switchToCodeThreads: Bool

    public init(isHiddenForThread: Bool, explicitlyShown: Bool, switchToCodeThreads: Bool) {
        self.isHiddenForThread = isHiddenForThread
        self.explicitlyShown = explicitlyShown
        self.switchToCodeThreads = switchToCodeThreads
    }
}

public enum CodeOverviewCardPolicy {
    /// Minimal card width matching Antigravity Overview and Codex Summary density.
    public static let cardWidth: Double = 204
    /// Trailing inline slot width (`4pt` gap + `204pt` card + `12pt` trailing inset).
    public static let inlineSlotWidth: Double = 220
    /// Minimum main canvas width where the inline Overview slot sits comfortably beside the conversation
    /// (default 1180pt window with 272pt sidebar yields 908pt).
    public static let inlineMinCanvasWidth: Double = 780
    /// Rows shown per section before collapsing overflow behind "See all".
    public static let collapsedRowLimit: Int = 4
    /// Maximum vertical height of a scrollable section list before internal scrolling kicks in.
    public static let maxSectionListHeight: Double = 260

    /// Upper height bound for a section list given the container's vertical proposal.
    public static func sectionListHeightLimit(
        availableHeight: Double?,
        maxHeight: Double = maxSectionListHeight
    ) -> Double {
        let cap = max(0, maxHeight)
        guard let availableHeight, availableHeight.isFinite else {
            return cap
        }
        return max(0, min(availableHeight, cap))
    }

    /// Resolved vertical height for a section list that hugs short content tightly without stretching
    /// to `maxHeight`, while capping tall expanded lists and respecting short windows.
    public static func resolvedSectionListHeight(
        measuredHeight: Double,
        availableHeight: Double?,
        maxHeight: Double = maxSectionListHeight
    ) -> Double {
        let limit = sectionListHeightLimit(availableHeight: availableHeight, maxHeight: maxHeight)
        guard measuredHeight.isFinite else { return limit }
        return max(0, min(measuredHeight, limit))
    }

    public static func hasInlineRoom(canvasWidth: Double, isInspectorPresented: Bool) -> Bool {
        !isInspectorPresented && canvasWidth >= inlineMinCanvasWidth
    }

    public static func presentation(
        hasActiveThread: Bool,
        hasOverviewContent: Bool,
        isInspectorPresented: Bool,
        canvasWidth: Double,
        isHiddenForThread: Bool,
        isExplicitlyShown: Bool
    ) -> CodeOverviewCardPresentation {
        guard hasActiveThread else { return .hidden }
        if hasInlineRoom(canvasWidth: canvasWidth, isInspectorPresented: isInspectorPresented) && hasOverviewContent {
            if !isHiddenForThread {
                return .inlineSide
            }
            return isExplicitlyShown ? .floatingOverlay : .hidden
        }
        return isExplicitlyShown ? .floatingOverlay : .hidden
    }

    public static func toggle(
        isInCodeThreads: Bool,
        hasActiveThread: Bool,
        hasOverviewContent: Bool,
        isInspectorPresented: Bool,
        canvasWidth: Double,
        isHiddenForThread: Bool,
        isExplicitlyShown: Bool
    ) -> CodeOverviewCardToggleResult {
        let inlineAvailable = hasInlineRoom(canvasWidth: canvasWidth, isInspectorPresented: isInspectorPresented) && hasOverviewContent
        if !isInCodeThreads {
            return CodeOverviewCardToggleResult(
                isHiddenForThread: inlineAvailable ? false : isHiddenForThread,
                explicitlyShown: !inlineAvailable,
                switchToCodeThreads: true
            )
        }
        let current = presentation(
            hasActiveThread: hasActiveThread,
            hasOverviewContent: hasOverviewContent,
            isInspectorPresented: isInspectorPresented,
            canvasWidth: canvasWidth,
            isHiddenForThread: isHiddenForThread,
            isExplicitlyShown: isExplicitlyShown
        )
        switch current {
        case .inlineSide:
            return CodeOverviewCardToggleResult(
                isHiddenForThread: true,
                explicitlyShown: false,
                switchToCodeThreads: false
            )
        case .floatingOverlay:
            return CodeOverviewCardToggleResult(
                isHiddenForThread: isHiddenForThread,
                explicitlyShown: false,
                switchToCodeThreads: false
            )
        case .hidden:
            if inlineAvailable {
                return CodeOverviewCardToggleResult(
                    isHiddenForThread: false,
                    explicitlyShown: false,
                    switchToCodeThreads: false
                )
            }
            return CodeOverviewCardToggleResult(
                isHiddenForThread: isHiddenForThread,
                explicitlyShown: true,
                switchToCodeThreads: false
            )
        }
    }
}

public struct CodeOverviewSideChatItem: Identifiable, Equatable, Sendable {
    public var id: String { thread.id }
    public let thread: CodeThread
    public let title: String
    public let preview: String?
    public let isRunning: Bool
    public let isOpen: Bool
    public let isUnasked: Bool

    public var canPromote: Bool {
        !isUnasked && !isRunning
    }
}

public enum CodeOverviewSupport {
    /// Whether a side chat still carries its initial placeholder name before any prompt was sent.
    public static func isUnaskedSideChat(_ thread: CodeThread) -> Bool {
        thread.title == "Side Chat" || thread.title == "사이드 챗"
    }

    /// Builds the Overview list of side chats for a parent thread in the input order (newest first).
    /// Completely empty auto-created slots (unasked, not running, no messages, no draft) are omitted.
    public static func sideChatItems(
        from sideChats: [CodeThread],
        openSideChatId: String?,
        runningThreadIds: Set<String>,
        messagesByThread: [String: [CodeMessage]],
        draftTextByThread: [String: String] = [:]
    ) -> [CodeOverviewSideChatItem] {
        var result: [CodeOverviewSideChatItem] = []
        result.reserveCapacity(sideChats.count)
        for side in sideChats {
            let isUnasked = isUnaskedSideChat(side)
            let isRunning = runningThreadIds.contains(side.id) || side.status == "running"
            let messages = messagesByThread[side.id] ?? []
            let draft = draftTextByThread[side.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if isUnasked && !isRunning && messages.isEmpty && draft.isEmpty {
                continue
            }
            let displayTitle: String = {
                if isUnasked {
                    return L("New Side Chat")
                }
                let trimmed = side.title.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? L("New Side Chat") : trimmed
            }()
            var preview = previewText(for: messages, draftText: draft.isEmpty ? nil : draft)
            if preview == displayTitle {
                preview = nil
            }
            result.append(
                CodeOverviewSideChatItem(
                    thread: side,
                    title: displayTitle,
                    preview: preview,
                    isRunning: isRunning,
                    isOpen: side.id == openSideChatId,
                    isUnasked: isUnasked
                )
            )
        }
        return result
    }

    /// Extracts a compact single-line preview from a side chat's cached messages or unsent draft.
    public static func previewText(
        for messages: [CodeMessage],
        draftText: String? = nil,
        maxLength: Int = 120
    ) -> String? {
        for message in messages.reversed() {
            if message.isCompactionMarker { continue }
            if let cleaned = compactLine(message.content, maxLength: maxLength) {
                return cleaned
            }
        }
        if let draftText {
            return compactLine(draftText, maxLength: maxLength)
        }
        return nil
    }

    private static func compactLine(_ raw: String, maxLength: Int) -> String? {
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        guard maxLength > 1, collapsed.count > maxLength else { return collapsed }
        let cutoff = collapsed.index(collapsed.startIndex, offsetBy: maxLength - 1)
        let prefix = collapsed[..<cutoff].trimmingCharacters(in: .whitespaces)
        return prefix + "…"
    }
}
