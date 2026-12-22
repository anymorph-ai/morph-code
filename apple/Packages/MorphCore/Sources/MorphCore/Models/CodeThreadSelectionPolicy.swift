import Foundation

/// Pure selection and foreground-viewing policy for Morph Code threads.
///
/// Guarantees that the sidebar (`selectedCodeThreadId`) and the main workspace (`selectedCodeThread`) never diverge,
/// that cold launches and workspace refreshes never auto-select a thread (avoiding unwanted read marks), and that
/// foreground read/review dismissal requires an explicit user selection or a dedicated bound thread window.
public enum CodeThreadSelectionPolicy {
    /// Resolves the open thread strictly from `selectedThreadId`.
    /// Never fabricates a fallback thread when `selectedThreadId` is `nil`, keeping sidebar and main canvas in lockstep.
    public static func resolveSelectedThread(
        selectedThreadId: String?,
        in threads: [CodeThread]
    ) -> CodeThread? {
        guard let id = selectedThreadId else { return nil }
        return threads.first(where: { $0.id == id })
    }

    /// Resolves which thread ID should remain selected after a workspace snapshot refreshes.
    ///
    /// Never auto-selects a thread on cold launch or when selection is empty, and clears selection if the open
    /// thread disappeared from the workspace instead of jumping to another thread.
    public static func resolveHydratedSelectionId(
        currentSelectedId: String?,
        threads: [CodeThread]
    ) -> String? {
        guard let currentSelectedId,
              threads.contains(where: { $0.id == currentSelectedId }) else {
            return nil
        }
        return currentSelectedId
    }

    /// Whether the member is explicitly viewing `threadId` in the foreground so unread or arrival indicators may clear.
    public static func isActivelyViewingThread(
        threadId: String,
        selectedThreadId: String?,
        isThreadOnScreen: Bool,
        isAppActive: Bool,
        didUserSelectThread: Bool,
        allowBoundWindow: Bool = false
    ) -> Bool {
        guard isAppActive else { return false }
        if allowBoundWindow { return true }
        return isThreadOnScreen && selectedThreadId == threadId && didUserSelectThread
    }
}
