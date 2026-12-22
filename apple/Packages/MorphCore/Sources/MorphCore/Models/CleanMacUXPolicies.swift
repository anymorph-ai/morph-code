import Foundation

/// Pure reconciliation rules for a pre-connected Morph Code thread SSE stream (`GET /v1/code/threads/{id}/stream`)
/// racing against `POST /v1/code/threads/{id}/messages`.
public enum CodeTurnReconcilePolicy {
    public enum ReadyAction: Equatable, Sendable {
        /// Ignore the pre-submit `ready` frame while `POST /messages` is still in flight; remember that a
        /// non-running `ready` arrived so post-submit reconciliation can catch a sub-10ms fast failure.
        case ignoreAndMarkPreSubmit
        /// The turn is already finished/failed on the server: end the live run and reload messages.
        case endRunAndReload
        /// Thread is still running or awaiting approval; keep streaming.
        case keepStreaming
    }

    public static func isActiveThreadStatus(_ status: String) -> Bool {
        status == "running" || status == "awaiting_approval"
    }

    /// Decides how to handle a `ready` SSE event for a live run.
    public static func actionOnReady(
        threadStatus: String,
        isSubmitting: Bool,
        wasPreConnectReady: Bool,
        sawLiveTurnEvent: Bool
    ) -> ReadyAction {
        if isActiveThreadStatus(threadStatus) {
            return .keepStreaming
        }
        if isSubmitting {
            return .ignoreAndMarkPreSubmit
        }
        // Once `POST /messages` has returned (`isSubmitting == false`), a fast-fail turn can already be in `"error"`
        // state before the SSE stream connects. Never drop an `"error"` ready frame; only ignore an `"idle"` frame
        // if it was the pre-connect ready AND we still expect a post-submit reconciliation to verify.
        if wasPreConnectReady && threadStatus != "error" && !sawLiveTurnEvent {
            return .ignoreAndMarkPreSubmit
        }
        return .endRunAndReload
    }

    /// Decides whether `reconcileStaleCodeLiveRuns` should end a live run given the latest server thread status.
    /// Uses `isSubmitting` (not `pendingPrompt == nil`) so a fast-failing turn is reconciled even during the
    /// 380ms optimistic submit glide window.
    public static func shouldEndLiveRunOnRefresh(
        threadStatus: String,
        isSubmitting: Bool
    ) -> Bool {
        guard !isSubmitting else { return false }
        return !isActiveThreadStatus(threadStatus)
    }

    /// Decides whether `reconcileStaleCodeLiveRuns` should end a live run whose thread ID is absent from the
    /// top-level `/v1/code/state` thread list. Hidden subagent threads are excluded from `/v1/code/state`, so
    /// they must only end when their own known subagent thread status is terminal.
    public static func shouldEndMissingLiveRunOnRefresh(
        isSubagent: Bool,
        subagentStatus: String?,
        isSubmitting: Bool,
        missingFromAuthoritativeState: Bool
    ) -> Bool {
        guard !isSubmitting else { return false }
        if isSubagent {
            guard let subagentStatus else { return false }
            return !isActiveThreadStatus(subagentStatus)
        }
        return missingFromAuthoritativeState
    }
}

/// Pure avatar initials extractor that ignores parenthetical annotations such as `"(로컬)"` or `"(Admin)"`
/// and leading punctuation so names like `"이 Mac (로컬)"` never render broken initials like `"이("`.
public enum MorphNameInitials {
    public static func initials(for name: String, isStandaloneLocal: Bool = false) -> String {
        if isStandaloneLocal {
            return "M"
        }
        let cleaned = stripParentheticals(from: name)
        let tokens = cleaned
            .split(whereSeparator: { $0.isWhitespace })
            .compactMap { firstAlphanumericSubstring(in: String($0)) }
            .filter { !$0.isEmpty }

        if tokens.count >= 2,
           let first = tokens.first?.first,
           let last = tokens.last?.first {
            return "\(first)\(last)"
        }
        if let single = tokens.first {
            return String(single.prefix(2))
        }
        let fallback = name.unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .prefix(2)
        if !fallback.isEmpty {
            return String(String.UnicodeScalarView(fallback))
        }
        return "M"
    }

    private static func stripParentheticals(from raw: String) -> String {
        var result = ""
        var depth = 0
        for ch in raw {
            if ch == "(" || ch == "[" || ch == "（" {
                depth += 1
            } else if ch == ")" || ch == "]" || ch == "）" {
                if depth > 0 { depth -= 1 }
            } else if depth == 0 {
                result.append(ch)
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func firstAlphanumericSubstring(in token: String) -> String? {
        let scalars = token.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        guard !scalars.isEmpty else { return nil }
        return String(String.UnicodeScalarView(scalars))
    }
}

/// Pure macOS multi-column width budgeting so opening or closing the Code Inspector on narrow displays (e.g. 1024pt)
/// never expands the NSWindow past the viewport and causes trailing clipping after the inspector closes.
public struct MorphMacWindowLayout: Equatable, Sendable {
    public static let minSidebarWidth: Double = 220
    public static let maxSidebarWidth: Double = 420
    public static let minInspectorWidth: Double = 300
    public static let minMainWidth: Double = 420
    public static let minChatListWidth: Double = 240

    /// Minimum window width constraint for `.frame(minWidth:)`. Uses column minimums rather than full user-dragged
    /// widths so toggling the inspector never forces the NSWindow wider than a 1024pt display.
    public static func windowMinWidth(
        isSidebarVisible: Bool,
        isChatActive: Bool,
        isRightPanePresented: Bool,
        isCodeMode: Bool,
        fixedPaneWidth: Double = 340
    ) -> Double {
        let side = isSidebarVisible ? minSidebarWidth : 0
        let chat = isChatActive ? minChatListWidth : 0
        let pane = isRightPanePresented ? (isCodeMode ? minInspectorWidth : fixedPaneWidth) : 0
        return side + chat + minMainWidth + pane
    }

    /// Keep the initial layout bounded until the window is measured. A wide display can then
    /// give a browser tab the entire area not reserved for the sidebar and the conversation.
    public static func inspectorWidthLimit(windowWidth: Double, isSidebarVisible: Bool, sidebarWidth: Double) -> Double {
        guard windowWidth > 0 else { return 760 }
        return max(minInspectorWidth, windowWidth - minMainWidth - (isSidebarVisible ? sidebarWidth : 0))
    }

    /// Effective rendered width of the Code Inspector clamped to the current window width so the main area never
    /// shrinks below `minMainWidth` and the window never overflows off-screen.
    public static func effectiveCodeInspectorWidth(
        preferred: Double,
        windowWidth: Double,
        isSidebarVisible: Bool,
        sidebarWidth: Double
    ) -> Double {
        let limit = inspectorWidthLimit(windowWidth: windowWidth, isSidebarVisible: isSidebarVisible, sidebarWidth: sidebarWidth)
        return min(limit, max(minInspectorWidth, preferred))
    }

    /// Whether opening the Code Inspector should automatically fold the sidebar to preserve room on narrow windows.
    public static func shouldFoldSidebarWhenOpeningCodeInspector(
        windowWidth: Double,
        sidebarWidth: Double
    ) -> Bool {
        guard windowWidth > 0 else { return false }
        return windowWidth < sidebarWidth + minMainWidth + minInspectorWidth
    }
}
