import Foundation

/// Pure state machine governing macOS hover cursor updates for AppKit views (`MorphMarkdownHostView`,
/// `NSTextView` subclasses, `NSTextField` subclasses) that can sit behind same-window SwiftUI `.overlay`s
/// such as Settings, dialogs, lightboxes, the full-view inspector, find bar, or composer dock.
///
/// AppKit's `NSTrackingArea(.inVisibleRect)` and `addCursorRect(visibleRect, ...)` clip only against ancestor
/// bounds and do not subtract sibling views or SwiftUI overlays. Without topmost hit-test gating, background
/// views continue setting `iBeam` / `pointingHand` cursors right through overlays on top of them.
public struct MacOverlayCursorPolicy: Equatable, Sendable {
    public enum CursorKind: Equatable, Sendable {
        case arrow
        case iBeam
        case pointingHand
        case other
    }

    public enum EventKind: Equatable, Sendable {
        case cursorUpdate
        case mouseMoved
        case mouseExited
    }

    public enum ManagedDecision: Equatable, Sendable {
        case apply(CursorKind)
        case resetToArrow
        case ignore
    }

    public enum NativeTextViewDecision: Equatable, Sendable {
        /// Forward the event directly to `super`.
        case forwardToSuper
        /// Refresh the view's cursor with a `.cursorUpdate` event (synthesizing one when handling `.mouseMoved`
        /// because `-[NSTextView cursorUpdate:]` calls `event.trackingArea`, which throws on `.mouseMoved`)
        /// before forwarding `mouseMoved(with:)`.
        case refreshAndForwardToSuper
        /// Clear the view's own stale cursor back to `.arrow` without calling `super`.
        case resetToArrow
        /// Drop the event without touching `NSCursor` or calling `super`.
        case ignore
    }

    public private(set) var appliedCursor: CursorKind?

    public init() {}

    public mutating func resetOwnership() {
        appliedCursor = nil
    }

    public mutating func recordAppliedCursor(_ kind: CursorKind?) {
        appliedCursor = kind
    }

    /// Evaluates cursor updates for views that directly call `NSCursor.*.set()` (such as `MorphMarkdownHostView`
    /// and `MorphFindNSTextField`).
    public mutating func evaluateManagedCursor(
        event: EventKind,
        isTopmostHitTarget: Bool,
        desiredCursor: CursorKind,
        hitTargetOwnsNativeCursor: Bool,
        currentCursorMatchesApplied: Bool
    ) -> ManagedDecision {
        switch event {
        case .cursorUpdate, .mouseMoved:
            if isTopmostHitTarget {
                appliedCursor = desiredCursor
                return .apply(desiredCursor)
            }
            return releaseOwnership(
                hitTargetOwnsNativeCursor: hitTargetOwnsNativeCursor,
                currentCursorMatchesApplied: currentCursorMatchesApplied
            ) ? .resetToArrow : .ignore

        case .mouseExited:
            return releaseOwnership(
                hitTargetOwnsNativeCursor: hitTargetOwnsNativeCursor,
                currentCursorMatchesApplied: currentCursorMatchesApplied
            ) ? .resetToArrow : .ignore
        }
    }

    /// Evaluates cursor updates for AppKit `NSTextView` subclasses whose `addCursorRect` is suppressed
    /// and whose cursor is driven by `cursorUpdate(with:)` and `mouseMoved(with:)`.
    public mutating func evaluateNativeTextView(
        event: EventKind,
        isTopmostHitTarget: Bool,
        hitTargetOwnsNativeCursor: Bool,
        currentCursorMatchesApplied: Bool
    ) -> NativeTextViewDecision {
        switch event {
        case .cursorUpdate:
            if isTopmostHitTarget {
                return .forwardToSuper
            }
            return releaseOwnership(
                hitTargetOwnsNativeCursor: hitTargetOwnsNativeCursor,
                currentCursorMatchesApplied: currentCursorMatchesApplied
            ) ? .resetToArrow : .ignore

        case .mouseMoved:
            if isTopmostHitTarget {
                return (appliedCursor == nil || !currentCursorMatchesApplied) ? .refreshAndForwardToSuper : .forwardToSuper
            }
            return releaseOwnership(
                hitTargetOwnsNativeCursor: hitTargetOwnsNativeCursor,
                currentCursorMatchesApplied: currentCursorMatchesApplied
            ) ? .resetToArrow : .ignore

        case .mouseExited:
            return releaseOwnership(
                hitTargetOwnsNativeCursor: hitTargetOwnsNativeCursor,
                currentCursorMatchesApplied: currentCursorMatchesApplied
            ) ? .resetToArrow : .ignore
        }
    }

    private mutating func releaseOwnership(
        hitTargetOwnsNativeCursor: Bool,
        currentCursorMatchesApplied: Bool
    ) -> Bool {
        let wasOwning = appliedCursor != nil
        appliedCursor = nil
        return wasOwning && !hitTargetOwnsNativeCursor && currentCursorMatchesApplied
    }
}
