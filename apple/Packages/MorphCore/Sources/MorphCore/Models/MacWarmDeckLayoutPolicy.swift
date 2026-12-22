import Foundation

/// Pure layout and visibility policy for macOS `MorphMacWarmDeck` hosts (`MorphCodeMacDeckShell`, Side Chat,
/// secondary thread windows, and read-only subagent panes).
///
/// Keeping `MorphMacWarmDeck` as a sibling behind `workspaceChrome` outside `.safeAreaInset(edge: .bottom)`
/// guarantees the bottom composer inset is applied exactly once (via `additionalSafeAreaInsets.bottom`),
/// preventing double-insetting where the scroll viewport, scrollbar, and jump-to-latest button are shifted
/// upward by an extra composer height.
public enum MacWarmDeckLayoutPolicy {
    /// How `MorphMacWarmDeck` is positioned relative to `.safeAreaInset(edge: .bottom) { composerDock() }`.
    public enum Placement: Equatable, Sendable {
        /// Mounted as a sibling outside `.safeAreaInset(edge: .bottom)`, spanning the full workspace height.
        /// Needs `composerSafeAreaBottom` forwarded to `additionalSafeAreaInsets.bottom`.
        case siblingOutsideSafeArea
        /// Mounted inside `.safeAreaInset(edge: .bottom)`, where the deck frame is already shrunk above the composer.
        /// Must NOT apply `composerSafeAreaBottom` again via `additionalSafeAreaInsets.bottom`.
        case nestedInsideSafeArea
    }

    /// Computes the `additionalSafeAreaInsets.bottom` value to assign to a child `NSHostingView` warm pane.
    public static func additionalBottomInset(
        placement: Placement,
        composerSafeAreaBottom: Double,
        hostBottomSafeArea: Double
    ) -> Double {
        guard placement == .siblingOutsideSafeArea else { return 0 }
        let composer = sanitizedNonNegative(composerSafeAreaBottom)
        let host = sanitizedNonNegative(hostBottomSafeArea)
        return max(0, composer - host)
    }

    /// Resolves the composer bottom inset passed to `MorphMacWarmDeckNSView.sync(...)`.
    /// Prefers a live positive measurement over stale cached values (so shrinking a multi-line composer never
    /// leaves stale extra padding), falls back to the latest observed inset before the first geometry pass,
    /// and returns `0` for read-only panes without a composer dock.
    public static func resolvedSyncBottomInset(
        reportedInset: Double,
        latestObservedInset: Double,
        isReadOnly: Bool
    ) -> Double {
        guard !isReadOnly else { return 0 }
        let reported = sanitizedNonNegative(reportedInset)
        if reported > 0.5 {
            return reported
        }
        return sanitizedNonNegative(latestObservedInset)
    }

    /// Determines whether the sibling warm deck should display its active pane.
    /// Main workspaces follow `isMainCodeWorkspaceVisible`; bound workspaces (Side Chat, secondary windows,
    /// subagent tabs) follow `isBoundActive` so switching the main window to Team/Staff never hides a secondary window.
    public static func isDeckVisible(
        isBoundWorkspace: Bool,
        isBoundActive: Bool,
        isMainCodeWorkspaceVisible: Bool,
        isConversationEmpty: Bool,
        hasActiveThread: Bool
    ) -> Bool {
        guard !isConversationEmpty, hasActiveThread else { return false }
        return isBoundWorkspace ? isBoundActive : isMainCodeWorkspaceVisible
    }

    private static func sanitizedNonNegative(_ value: Double) -> Double {
        value.isFinite ? max(0, value) : 0
    }
}
