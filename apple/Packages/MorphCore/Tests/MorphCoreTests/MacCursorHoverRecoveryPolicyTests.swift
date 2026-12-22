import XCTest
@testable import MorphCore

final class MacCursorHoverRecoveryPolicyTests: XCTestCase {
    func testInitialLaunchRevealsOnFirstPointerEventThenThrottles() {
        var policy = MacCursorHoverRecoveryPolicy()
        let start = MacCursorHoverRecoveryPolicy.Point(x: 120, y: 300)

        XCTAssertTrue(policy.shouldRevealOnPointerEvent(kind: .mouseMoved, timestamp: 1.0, mouseLocation: start))
        XCTAssertFalse(policy.cursorPotentiallyObscured)

        // Rapid subsequent moves stay quiet until the fallback interval elapses.
        XCTAssertFalse(policy.shouldRevealOnPointerEvent(kind: .mouseMoved, timestamp: 1.016, mouseLocation: .init(x: 125, y: 300)))
        XCTAssertFalse(policy.shouldRevealOnPointerEvent(kind: .mouseMoved, timestamp: 1.50, mouseLocation: .init(x: 140, y: 300)))
        XCTAssertTrue(
            policy.shouldRevealOnPointerEvent(
                kind: .mouseMoved,
                timestamp: 1.0 + MacCursorHoverRecoveryPolicy.activeMoveFallbackInterval,
                mouseLocation: .init(x: 160, y: 300)
            )
        )
    }

    func testKeyDownDoesNotRevealOnStaleOrSubPixelMovesThenRevealsImmediatelyAndConfirmsAfterSettle() {
        var policy = MacCursorHoverRecoveryPolicy()
        _ = policy.shouldRevealOnPointerEvent(kind: .mouseMoved, timestamp: 1.0, mouseLocation: .init(x: 100, y: 100))

        let keyPoint = MacCursorHoverRecoveryPolicy.Point(x: 550, y: 87)
        policy.recordKeyDown(timestamp: 10.0, mouseLocation: keyPoint)
        XCTAssertTrue(policy.cursorPotentiallyObscured)

        // Pre-keyDown queued mouseMoved or stationary sub-pixel jitter must not consume the reveal.
        XCTAssertFalse(policy.shouldRevealOnPointerEvent(kind: .mouseMoved, timestamp: 9.99, mouseLocation: .init(x: 560, y: 90)))
        XCTAssertFalse(policy.shouldRevealOnPointerEvent(kind: .mouseMoved, timestamp: 10.01, mouseLocation: .init(x: 550.2, y: 87.1)))
        XCTAssertFalse(policy.didImmediateReveal)

        // Deliberate pointer movement immediately reveals cursor so SwiftUI NSHostingView.handleHover succeeds.
        XCTAssertTrue(policy.shouldRevealOnPointerEvent(kind: .mouseMoved, timestamp: 10.05, mouseLocation: .init(x: 545, y: 87)))
        XCTAssertTrue(policy.didImmediateReveal)
        XCTAssertFalse(policy.didSettleReveal)

        // Intermediate frames before settle interval do not spam IPC.
        XCTAssertFalse(policy.shouldRevealOnPointerEvent(kind: .mouseMoved, timestamp: 10.10, mouseLocation: .init(x: 500, y: 120)))

        // One settle confirmation after async IME/AppKit window clears cursorPotentiallyObscured.
        XCTAssertTrue(
            policy.shouldRevealOnPointerEvent(
                kind: .mouseMoved,
                timestamp: 10.0 + MacCursorHoverRecoveryPolicy.settleConfirmInterval,
                mouseLocation: .init(x: 200, y: 400)
            )
        )
        XCTAssertTrue(policy.didSettleReveal)
        XCTAssertFalse(policy.cursorPotentiallyObscured)

        // Further moves are quiet until the fallback interval.
        XCTAssertFalse(policy.shouldRevealOnPointerEvent(kind: .mouseMoved, timestamp: 10.30, mouseLocation: .init(x: 180, y: 450)))
    }

    func testClickEnterAndScrollRevealImmediatelyEvenWithoutPointerTravel() {
        for kind in [
            MacCursorHoverRecoveryPolicy.PointerEventKind.mouseEntered,
            .mouseExited,
            .mouseDown,
            .scrollWheel,
        ] {
            var policy = MacCursorHoverRecoveryPolicy()
            _ = policy.shouldRevealOnPointerEvent(kind: .mouseMoved, timestamp: 1.0, mouseLocation: .init(x: 10, y: 10))
            let pt = MacCursorHoverRecoveryPolicy.Point(x: 550, y: 87)
            policy.recordKeyDown(timestamp: 5.0, mouseLocation: pt)
            XCTAssertTrue(
                policy.shouldRevealOnPointerEvent(kind: kind, timestamp: 5.02, mouseLocation: pt),
                "Expected immediate reveal for \(kind)"
            )
        }
    }

    func testWindowActivationAndPromptSubmitArmNextPointerMoveReveal() {
        var policy = MacCursorHoverRecoveryPolicy()
        _ = policy.shouldRevealOnPointerEvent(kind: .mouseMoved, timestamp: 1.0, mouseLocation: .init(x: 10, y: 10))
        XCTAssertFalse(policy.cursorPotentiallyObscured)

        policy.recordWindowActivation(timestamp: 1.1)
        XCTAssertTrue(policy.shouldRevealOnPointerEvent(kind: .mouseMoved, timestamp: 1.12, mouseLocation: .init(x: 10, y: 10)))
        XCTAssertFalse(policy.cursorPotentiallyObscured)

        policy.recordPromptSubmitReveal(timestamp: 2.0)
        XCTAssertTrue(policy.shouldRevealOnPointerEvent(kind: .mouseMoved, timestamp: 2.05, mouseLocation: .init(x: 550, y: 87)))
        XCTAssertFalse(policy.cursorPotentiallyObscured)
    }

    func testSubsequentKeyDownResetsRevealCycle() {
        var policy = MacCursorHoverRecoveryPolicy()
        policy.recordKeyDown(timestamp: 1.0, mouseLocation: .init(x: 100, y: 100))
        XCTAssertTrue(policy.shouldRevealOnPointerEvent(kind: .mouseMoved, timestamp: 1.05, mouseLocation: .init(x: 120, y: 100)))
        XCTAssertTrue(policy.shouldRevealOnPointerEvent(kind: .mouseMoved, timestamp: 1.25, mouseLocation: .init(x: 140, y: 100)))
        XCTAssertFalse(policy.cursorPotentiallyObscured)

        // Typing another character re-arms immediate + settle reveals.
        policy.recordKeyDown(timestamp: 2.0, mouseLocation: .init(x: 140, y: 100))
        XCTAssertTrue(policy.cursorPotentiallyObscured)
        XCTAssertFalse(policy.didImmediateReveal)
        XCTAssertFalse(policy.didSettleReveal)
        XCTAssertTrue(policy.shouldRevealOnPointerEvent(kind: .mouseMoved, timestamp: 2.05, mouseLocation: .init(x: 145, y: 100)))
    }
}
