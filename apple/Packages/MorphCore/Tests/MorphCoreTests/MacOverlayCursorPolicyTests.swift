import XCTest
@testable import MorphCore

final class MacOverlayCursorPolicyTests: XCTestCase {
    func testOccludedViewWithoutOwnershipIgnoresCursorAndMoveEvents() {
        var policy = MacOverlayCursorPolicy()

        XCTAssertEqual(
            policy.evaluateManagedCursor(
                event: .cursorUpdate,
                isTopmostHitTarget: false,
                desiredCursor: .iBeam,
                hitTargetOwnsNativeCursor: false,
                currentCursorMatchesApplied: false
            ),
            .ignore
        )
        XCTAssertEqual(
            policy.evaluateManagedCursor(
                event: .mouseMoved,
                isTopmostHitTarget: false,
                desiredCursor: .pointingHand,
                hitTargetOwnsNativeCursor: false,
                currentCursorMatchesApplied: false
            ),
            .ignore
        )
        XCTAssertNil(policy.appliedCursor)
    }

    func testVisibleViewAppliesTextAndLinkCursors() {
        var policy = MacOverlayCursorPolicy()

        XCTAssertEqual(
            policy.evaluateManagedCursor(
                event: .cursorUpdate,
                isTopmostHitTarget: true,
                desiredCursor: .iBeam,
                hitTargetOwnsNativeCursor: false,
                currentCursorMatchesApplied: false
            ),
            .apply(.iBeam)
        )
        XCTAssertEqual(policy.appliedCursor, .iBeam)

        XCTAssertEqual(
            policy.evaluateManagedCursor(
                event: .mouseMoved,
                isTopmostHitTarget: true,
                desiredCursor: .pointingHand,
                hitTargetOwnsNativeCursor: false,
                currentCursorMatchesApplied: true
            ),
            .apply(.pointingHand)
        )
        XCTAssertEqual(policy.appliedCursor, .pointingHand)
    }

    func testBecomingOccludedResetsOwnedCursorOnceWhenOverlayHasNoNativeCursor() {
        var policy = MacOverlayCursorPolicy()
        _ = policy.evaluateManagedCursor(
            event: .mouseMoved,
            isTopmostHitTarget: true,
            desiredCursor: .pointingHand,
            hitTargetOwnsNativeCursor: false,
            currentCursorMatchesApplied: false
        )
        XCTAssertEqual(policy.appliedCursor, .pointingHand)

        // Overlay (e.g. Settings modal or composer card background) now covers the view while cursor is still stale.
        XCTAssertEqual(
            policy.evaluateManagedCursor(
                event: .mouseMoved,
                isTopmostHitTarget: false,
                desiredCursor: .pointingHand,
                hitTargetOwnsNativeCursor: false,
                currentCursorMatchesApplied: true
            ),
            .resetToArrow
        )
        XCTAssertNil(policy.appliedCursor)

        // Subsequent moves over the overlay must never touch the cursor again.
        XCTAssertEqual(
            policy.evaluateManagedCursor(
                event: .mouseMoved,
                isTopmostHitTarget: false,
                desiredCursor: .iBeam,
                hitTargetOwnsNativeCursor: false,
                currentCursorMatchesApplied: false
            ),
            .ignore
        )
    }

    func testBecomingOccludedDoesNotClobberFrontButtonOrTextFieldCursor() {
        var policy = MacOverlayCursorPolicy()
        _ = policy.evaluateManagedCursor(
            event: .mouseMoved,
            isTopmostHitTarget: true,
            desiredCursor: .iBeam,
            hitTargetOwnsNativeCursor: false,
            currentCursorMatchesApplied: false
        )

        // Front SwiftUI button already switched the cursor to pointingHand.
        XCTAssertEqual(
            policy.evaluateManagedCursor(
                event: .mouseMoved,
                isTopmostHitTarget: false,
                desiredCursor: .iBeam,
                hitTargetOwnsNativeCursor: false,
                currentCursorMatchesApplied: false
            ),
            .ignore
        )
        XCTAssertNil(policy.appliedCursor)

        // Re-acquire ownership and then move directly onto a front Settings search NSTextField.
        _ = policy.evaluateManagedCursor(
            event: .mouseMoved,
            isTopmostHitTarget: true,
            desiredCursor: .iBeam,
            hitTargetOwnsNativeCursor: false,
            currentCursorMatchesApplied: false
        )
        XCTAssertEqual(
            policy.evaluateManagedCursor(
                event: .mouseMoved,
                isTopmostHitTarget: false,
                desiredCursor: .iBeam,
                hitTargetOwnsNativeCursor: true,
                currentCursorMatchesApplied: true
            ),
            .ignore
        )
        XCTAssertNil(policy.appliedCursor)
    }

    func testMouseExitedResetsOnlyWhenOwningAndCursorUnchanged() {
        var policy = MacOverlayCursorPolicy()

        // Exiting while never owning does nothing.
        XCTAssertEqual(
            policy.evaluateManagedCursor(
                event: .mouseExited,
                isTopmostHitTarget: false,
                desiredCursor: .iBeam,
                hitTargetOwnsNativeCursor: false,
                currentCursorMatchesApplied: false
            ),
            .ignore
        )

        // Acquire ownership, then exit into blank background.
        _ = policy.evaluateManagedCursor(
            event: .cursorUpdate,
            isTopmostHitTarget: true,
            desiredCursor: .iBeam,
            hitTargetOwnsNativeCursor: false,
            currentCursorMatchesApplied: false
        )
        XCTAssertEqual(
            policy.evaluateManagedCursor(
                event: .mouseExited,
                isTopmostHitTarget: false,
                desiredCursor: .iBeam,
                hitTargetOwnsNativeCursor: false,
                currentCursorMatchesApplied: true
            ),
            .resetToArrow
        )
        XCTAssertNil(policy.appliedCursor)

        // Acquire ownership, then exit directly into an adjacent button that already set pointingHand.
        _ = policy.evaluateManagedCursor(
            event: .cursorUpdate,
            isTopmostHitTarget: true,
            desiredCursor: .iBeam,
            hitTargetOwnsNativeCursor: false,
            currentCursorMatchesApplied: false
        )
        XCTAssertEqual(
            policy.evaluateManagedCursor(
                event: .mouseExited,
                isTopmostHitTarget: false,
                desiredCursor: .iBeam,
                hitTargetOwnsNativeCursor: false,
                currentCursorMatchesApplied: false
            ),
            .ignore
        )
        XCTAssertNil(policy.appliedCursor)
    }

    func testResetOwnershipPreventsStaleResetAfterActivationSwap() {
        var policy = MacOverlayCursorPolicy()
        _ = policy.evaluateManagedCursor(
            event: .mouseMoved,
            isTopmostHitTarget: true,
            desiredCursor: .iBeam,
            hitTargetOwnsNativeCursor: false,
            currentCursorMatchesApplied: false
        )
        policy.resetOwnership()
        XCTAssertNil(policy.appliedCursor)

        XCTAssertEqual(
            policy.evaluateManagedCursor(
                event: .mouseExited,
                isTopmostHitTarget: false,
                desiredCursor: .iBeam,
                hitTargetOwnsNativeCursor: false,
                currentCursorMatchesApplied: true
            ),
            .ignore
        )
    }

    func testNativeTextViewPolicyGuardsOcclusionAndRefreshesAfterUncover() {
        var policy = MacOverlayCursorPolicy()

        // Covered by Settings: never forward cursorUpdate or mouseMoved to NSTextView.
        XCTAssertEqual(
            policy.evaluateNativeTextView(
                event: .cursorUpdate,
                isTopmostHitTarget: false,
                hitTargetOwnsNativeCursor: false,
                currentCursorMatchesApplied: false
            ),
            .ignore
        )
        XCTAssertEqual(
            policy.evaluateNativeTextView(
                event: .mouseMoved,
                isTopmostHitTarget: false,
                hitTargetOwnsNativeCursor: false,
                currentCursorMatchesApplied: false
            ),
            .ignore
        )

        // Settings dismissed; first mouseMoved over the uncovered text view refreshes cursorUpdate too.
        XCTAssertEqual(
            policy.evaluateNativeTextView(
                event: .mouseMoved,
                isTopmostHitTarget: true,
                hitTargetOwnsNativeCursor: true,
                currentCursorMatchesApplied: false
            ),
            .refreshAndForwardToSuper
        )
        policy.recordAppliedCursor(.iBeam)

        // Subsequent mouseMoved while already owning only forwards mouseMoved.
        XCTAssertEqual(
            policy.evaluateNativeTextView(
                event: .mouseMoved,
                isTopmostHitTarget: true,
                hitTargetOwnsNativeCursor: true,
                currentCursorMatchesApplied: true
            ),
            .forwardToSuper
        )

        // Normal cursorUpdate when visible forwards directly.
        XCTAssertEqual(
            policy.evaluateNativeTextView(
                event: .cursorUpdate,
                isTopmostHitTarget: true,
                hitTargetOwnsNativeCursor: true,
                currentCursorMatchesApplied: true
            ),
            .forwardToSuper
        )

        // Overlay appears while cursor is still iBeam: reset to arrow once, never call super.
        XCTAssertEqual(
            policy.evaluateNativeTextView(
                event: .cursorUpdate,
                isTopmostHitTarget: false,
                hitTargetOwnsNativeCursor: false,
                currentCursorMatchesApplied: true
            ),
            .resetToArrow
        )
        XCTAssertNil(policy.appliedCursor)
    }

    func testNativeTextViewMouseMovedRefreshesWhenExternalCursorResetOccurred() {
        var policy = MacOverlayCursorPolicy()
        policy.recordAppliedCursor(.iBeam)

        // An overlay or focus transition reset the global cursor to `.arrow` without delivering `mouseExited`.
        // The first `.mouseMoved` back on the uncovered text view must refresh the cursor instead of staying `.arrow`.
        XCTAssertEqual(
            policy.evaluateNativeTextView(
                event: .mouseMoved,
                isTopmostHitTarget: true,
                hitTargetOwnsNativeCursor: true,
                currentCursorMatchesApplied: false
            ),
            .refreshAndForwardToSuper
        )
    }
}
