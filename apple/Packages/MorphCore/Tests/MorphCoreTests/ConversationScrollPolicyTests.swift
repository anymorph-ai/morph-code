import XCTest
@testable import MorphCore

final class ConversationScrollPolicyTests: XCTestCase {
    func testSubmitAtBottomDefersUntilNewMessageLayoutAndCoalescesInsetShrinks() {
        var policy = ConversationScrollPolicy()
        let t0 = Date(timeIntervalSince1970: 1_000)

        // Resting at bottom of a 2000pt conversation.
        let initial = ConversationScrollPolicy.Metrics(
            contentHeight: 2000,
            containerHeight: 700,
            topInset: 50,
            bottomInset: 150,
            offset: 1250
        )
        XCTAssertEqual(
            policy.geometryChanged(
                from: initial,
                to: initial,
                now: t0,
                isUserInteracting: false,
                isProgrammaticAnimating: false,
                reduceMotion: false
            ),
            .none
        )

        // Submit while already at bottom: arms animation window without firing a premature scroll.
        XCTAssertEqual(policy.submitTriggered(now: t0, reduceMotion: false), .none)
        XCTAssertTrue(policy.followsLatest)

        // Same frame: optimistic user bubble + live turn grow contentHeight by 120pt -> single animateToBottom.
        let grown = ConversationScrollPolicy.Metrics(
            contentHeight: 2120,
            containerHeight: 700,
            topInset: 50,
            bottomInset: 150,
            offset: 1250
        )
        XCTAssertEqual(
            policy.geometryChanged(
                from: initial,
                to: grown,
                now: t0.addingTimeInterval(0.01),
                isUserInteracting: false,
                isProgrammaticAnimating: false,
                reduceMotion: false
            ),
            .animateToBottom
        )

        // Subsequent frames: shelf/composer bottomInset animates smaller while scroll is mid-flight.
        // Must NOT restart the spring scroll animation.
        let shelfFrame1 = ConversationScrollPolicy.Metrics(
            contentHeight: 2120,
            containerHeight: 710,
            topInset: 50,
            bottomInset: 140,
            offset: 1280
        )
        XCTAssertEqual(
            policy.geometryChanged(
                from: grown,
                to: shelfFrame1,
                now: t0.addingTimeInterval(0.03),
                isUserInteracting: false,
                isProgrammaticAnimating: true,
                reduceMotion: false
            ),
            .none
        )

        let shelfFrame2 = ConversationScrollPolicy.Metrics(
            contentHeight: 2120,
            containerHeight: 724,
            topInset: 50,
            bottomInset: 126,
            offset: 1315
        )
        XCTAssertEqual(
            policy.geometryChanged(
                from: shelfFrame1,
                to: shelfFrame2,
                now: t0.addingTimeInterval(0.05),
                isUserInteracting: false,
                isProgrammaticAnimating: true,
                reduceMotion: false
            ),
            .none
        )
    }

    func testMultiLineComposerCollapseOnSubmitDoesNotDropFollowState() {
        var policy = ConversationScrollPolicy()
        let t0 = Date(timeIntervalSince1970: 2_000)

        // 3-line composer shrinks containerHeight to 650; user rests at bottom (offset 1300).
        let before = ConversationScrollPolicy.Metrics(
            contentHeight: 2000,
            containerHeight: 650,
            topInset: 50,
            bottomInset: 170,
            offset: 1300
        )
        _ = policy.geometryChanged(
            from: before,
            to: before,
            now: t0,
            isUserInteracting: false,
            isProgrammaticAnimating: false,
            reduceMotion: false
        )
        _ = policy.submitTriggered(now: t0, reduceMotion: false)

        // Composer clears to 1 line (bottomInset 170 -> 120, containerHeight 650 -> 700),
        // NSScrollView clamps offset down 1300 -> 1250 (moved = -50), while new message grows contentHeight 2000 -> 2120.
        let after = ConversationScrollPolicy.Metrics(
            contentHeight: 2120,
            containerHeight: 700,
            topInset: 50,
            bottomInset: 120,
            offset: 1250
        )
        let command = policy.geometryChanged(
            from: before,
            to: after,
            now: t0.addingTimeInterval(0.01),
            isUserInteracting: false,
            isProgrammaticAnimating: false,
            reduceMotion: false
        )
        XCTAssertTrue(policy.followsLatest)
        XCTAssertEqual(command, .animateToBottom)
    }

    func testUserScrollUpWhileStreamingImmediatelyStopsFollowing() {
        var policy = ConversationScrollPolicy()
        let t0 = Date(timeIntervalSince1970: 3_000)

        let atBottom = ConversationScrollPolicy.Metrics(
            contentHeight: 2000,
            containerHeight: 700,
            topInset: 50,
            bottomInset: 120,
            offset: 1250
        )
        // Streaming grows content while the user simultaneously scrolls upward by 30pt.
        let scrolledUpWhileStreaming = ConversationScrollPolicy.Metrics(
            contentHeight: 2024,
            containerHeight: 700,
            topInset: 50,
            bottomInset: 120,
            offset: 1220
        )
        let command = policy.geometryChanged(
            from: atBottom,
            to: scrolledUpWhileStreaming,
            now: t0,
            isUserInteracting: true,
            isProgrammaticAnimating: false,
            reduceMotion: false
        )
        XCTAssertFalse(policy.followsLatest)
        XCTAssertEqual(command, .none)

        // Subsequent streaming updates must not pull the reader back down.
        let moreStreaming = ConversationScrollPolicy.Metrics(
            contentHeight: 2080,
            containerHeight: 700,
            topInset: 50,
            bottomInset: 120,
            offset: 1220
        )
        XCTAssertEqual(
            policy.geometryChanged(
                from: scrolledUpWhileStreaming,
                to: moreStreaming,
                now: t0.addingTimeInterval(0.1),
                isUserInteracting: false,
                isProgrammaticAnimating: false,
                reduceMotion: false
            ),
            .none
        )
    }

    func testSubmitWhileScrolledUpStartsAnimatingImmediately() {
        var policy = ConversationScrollPolicy()
        let t0 = Date(timeIntervalSince1970: 4_000)

        let scrolledUp = ConversationScrollPolicy.Metrics(
            contentHeight: 2000,
            containerHeight: 700,
            topInset: 50,
            bottomInset: 120,
            offset: 600
        )
        _ = policy.geometryChanged(
            from: ConversationScrollPolicy.Metrics(
                contentHeight: 2000,
                containerHeight: 700,
                topInset: 50,
                bottomInset: 120,
                offset: 1250
            ),
            to: scrolledUp,
            now: t0,
            isUserInteracting: true,
            isProgrammaticAnimating: false,
            reduceMotion: false
        )
        XCTAssertFalse(policy.followsLatest)

        XCTAssertEqual(policy.submitTriggered(now: t0.addingTimeInterval(1), reduceMotion: false), .animateToBottom)
        XCTAssertTrue(policy.followsLatest)
    }

    func testShortConversationNeverTriggersScrollOnSubmit() {
        var policy = ConversationScrollPolicy()
        let t0 = Date(timeIntervalSince1970: 5_000)

        let before = ConversationScrollPolicy.Metrics(
            contentHeight: 200,
            containerHeight: 700,
            topInset: 50,
            bottomInset: 150,
            offset: -50
        )
        _ = policy.submitTriggered(now: t0, reduceMotion: false)

        let after = ConversationScrollPolicy.Metrics(
            contentHeight: 320,
            containerHeight: 730,
            topInset: 50,
            bottomInset: 120,
            offset: -50
        )
        XCTAssertEqual(
            policy.geometryChanged(
                from: before,
                to: after,
                now: t0.addingTimeInterval(0.01),
                isUserInteracting: false,
                isProgrammaticAnimating: false,
                reduceMotion: false
            ),
            .none
        )
    }

    func testReduceMotionAlwaysJumpsWithoutAnimation() {
        var policy = ConversationScrollPolicy()
        let t0 = Date(timeIntervalSince1970: 6_000)

        XCTAssertEqual(policy.submitTriggered(now: t0, reduceMotion: true), .jumpToBottom)
        XCTAssertEqual(policy.jumpToLatestTapped(reduceMotion: true), .jumpToBottom)
    }

    func testStreamingAfterAnimationWindowJumpsToBottom() {
        var policy = ConversationScrollPolicy()
        let t0 = Date(timeIntervalSince1970: 7_000)

        let before = ConversationScrollPolicy.Metrics(
            contentHeight: 2000,
            containerHeight: 700,
            topInset: 50,
            bottomInset: 120,
            offset: 1250
        )
        _ = policy.submitTriggered(now: t0, animationWindow: 0.40, reduceMotion: false)

        let afterWindow = ConversationScrollPolicy.Metrics(
            contentHeight: 2040,
            containerHeight: 700,
            topInset: 50,
            bottomInset: 120,
            offset: 1250
        )
        XCTAssertEqual(
            policy.geometryChanged(
                from: before,
                to: afterWindow,
                now: t0.addingTimeInterval(0.60),
                isUserInteracting: false,
                isProgrammaticAnimating: false,
                reduceMotion: false
            ),
            .jumpToBottom
        )
    }

    func testShortRoomOlderHistoryPrependDoesNotSnapBackToBottom() {
        var policy = ConversationScrollPolicy()
        let t0 = Date(timeIntervalSince1970: 8_000)

        // Short room fits inside container, so policy starts following latest.
        let shortBefore = ConversationScrollPolicy.Metrics(
            contentHeight: 240,
            containerHeight: 650,
            topInset: 0,
            bottomInset: 0,
            offset: 0
        )
        XCTAssertEqual(
            policy.geometryChanged(
                from: shortBefore,
                to: shortBefore,
                now: t0,
                isUserInteracting: false,
                isProgrammaticAnimating: false,
                reduceMotion: false
            ),
            .none
        )
        XCTAssertTrue(policy.followsLatest)

        // User taps "이전 메시지 더 보기": prepend begins and older anchor request fires.
        policy.setHistoryPrependInProgress(true, now: t0)
        XCTAssertFalse(policy.followsLatest)

        // Spinner layout tick while still short must not re-engage followsLatest.
        let spinnerFrame = ConversationScrollPolicy.Metrics(
            contentHeight: 260,
            containerHeight: 650,
            topInset: 0,
            bottomInset: 0,
            offset: 0
        )
        XCTAssertEqual(
            policy.geometryChanged(
                from: shortBefore,
                to: spinnerFrame,
                now: t0.addingTimeInterval(0.1),
                isUserInteracting: false,
                isProgrammaticAnimating: false,
                reduceMotion: false
            ),
            .none
        )
        XCTAssertFalse(policy.followsLatest)

        // Older messages arrive and grow contentHeight dramatically; anchor request fires.
        policy.setHistoryPrependInProgress(false, now: t0.addingTimeInterval(0.5))
        policy.pauseFollowForAnchor(now: t0.addingTimeInterval(0.5))
        let prepended = ConversationScrollPolicy.Metrics(
            contentHeight: 2200,
            containerHeight: 650,
            topInset: 0,
            bottomInset: 0,
            offset: 1100
        )
        XCTAssertEqual(
            policy.geometryChanged(
                from: spinnerFrame,
                to: prepended,
                now: t0.addingTimeInterval(0.55),
                isUserInteracting: false,
                isProgrammaticAnimating: false,
                reduceMotion: false
            ),
            .none
        )
        XCTAssertFalse(policy.followsLatest)

        // Tapping jump-to-latest or submitting a new message resumes following immediately.
        XCTAssertEqual(policy.jumpToLatestTapped(reduceMotion: false), .animateToBottom)
        XCTAssertTrue(policy.followsLatest)
    }

    func testIOSTopAndBottomInsetSettlingOnEntryDoesNotDropFollowState() {
        var policy = ConversationScrollPolicy()
        let t0 = Date(timeIntervalSince1970: 10_000)

        let beforeInsets = ConversationScrollPolicy.Metrics(
            contentHeight: 4000,
            containerHeight: 852,
            topInset: 0,
            bottomInset: 0,
            offset: 3148
        )
        XCTAssertEqual(
            policy.geometryChanged(
                from: beforeInsets,
                to: beforeInsets,
                now: t0,
                isUserInteracting: false,
                isProgrammaticAnimating: false,
                reduceMotion: false
            ),
            .none
        )

        // Safe area topInset (0 -> 59) and composer bottomInset (0 -> 150) apply; container shrinks to 643.
        // UIScrollView shifts contentOffset.y by -59 so visibleTop (offset + topInset) stays at 3148.
        let afterInsets = ConversationScrollPolicy.Metrics(
            contentHeight: 4000,
            containerHeight: 643,
            topInset: 59,
            bottomInset: 150,
            offset: 3089
        )
        let insetCommand = policy.geometryChanged(
            from: beforeInsets,
            to: afterInsets,
            now: t0.addingTimeInterval(0.016),
            isUserInteracting: false,
            isProgrammaticAnimating: false,
            reduceMotion: false
        )
        XCTAssertTrue(policy.followsLatest)
        XCTAssertEqual(insetCommand, .jumpToBottom)

        // Subsequent async hydration grows contentHeight 4000 -> 8500 and must still jump to bottom.
        let hydrated = ConversationScrollPolicy.Metrics(
            contentHeight: 8500,
            containerHeight: 643,
            topInset: 59,
            bottomInset: 150,
            offset: 3298
        )
        let hydrateCommand = policy.geometryChanged(
            from: afterInsets,
            to: hydrated,
            now: t0.addingTimeInterval(0.18),
            isUserInteracting: false,
            isProgrammaticAnimating: false,
            reduceMotion: false
        )
        XCTAssertTrue(policy.followsLatest)
        XCTAssertEqual(hydrateCommand, .jumpToBottom)
    }

    func testInitialGeometryOffBottomJumpsToBottomImmediately() {
        var policy = ConversationScrollPolicy()
        let t0 = Date(timeIntervalSince1970: 11_000)

        let openedMidThread = ConversationScrollPolicy.Metrics(
            contentHeight: 6000,
            containerHeight: 643,
            topInset: 59,
            bottomInset: 150,
            offset: 2400
        )
        let command = policy.geometryChanged(
            from: openedMidThread,
            to: openedMidThread,
            now: t0,
            isUserInteracting: false,
            isProgrammaticAnimating: false,
            reduceMotion: false
        )
        XCTAssertTrue(policy.followsLatest)
        XCTAssertEqual(command, .jumpToBottom)
    }

    func testPartialJumpToBottomRetriesUntilSettledWithBoundedCap() {
        var policy = ConversationScrollPolicy()
        let t0 = Date(timeIntervalSince1970: 12_000)

        let empty = ConversationScrollPolicy.Metrics(
            contentHeight: 90,
            containerHeight: 643,
            topInset: 59,
            bottomInset: 150,
            offset: -59
        )
        _ = policy.geometryChanged(
            from: empty,
            to: empty,
            now: t0,
            isUserInteracting: false,
            isProgrammaticAnimating: false,
            reduceMotion: false
        )

        let loadedAtTop = ConversationScrollPolicy.Metrics(
            contentHeight: 10_000,
            containerHeight: 643,
            topInset: 59,
            bottomInset: 150,
            offset: -59
        )
        XCTAssertEqual(
            policy.geometryChanged(
                from: empty,
                to: loadedAtTop,
                now: t0.addingTimeInterval(0.05),
                isUserInteracting: false,
                isProgrammaticAnimating: false,
                reduceMotion: false
            ),
            .jumpToBottom
        )

        let halfway = ConversationScrollPolicy.Metrics(
            contentHeight: 10_000,
            containerHeight: 643,
            topInset: 59,
            bottomInset: 150,
            offset: 4500
        )
        XCTAssertEqual(
            policy.geometryChanged(
                from: loadedAtTop,
                to: halfway,
                now: t0.addingTimeInterval(0.08),
                isUserInteracting: false,
                isProgrammaticAnimating: false,
                reduceMotion: false
            ),
            .jumpToBottom
        )

        let atBottom = ConversationScrollPolicy.Metrics(
            contentHeight: 10_000,
            containerHeight: 643,
            topInset: 59,
            bottomInset: 150,
            offset: 9298
        )
        XCTAssertEqual(
            policy.geometryChanged(
                from: halfway,
                to: atBottom,
                now: t0.addingTimeInterval(0.10),
                isUserInteracting: false,
                isProgrammaticAnimating: false,
                reduceMotion: false
            ),
            .none
        )
        XCTAssertEqual(policy.pendingBottomSettleRetries, 0)
    }

    func testSettleRetriesStopAtMaxCapWhenScrollCannotAdvance() {
        var policy = ConversationScrollPolicy()
        let t0 = Date(timeIntervalSince1970: 12_500)

        let stuck = ConversationScrollPolicy.Metrics(
            contentHeight: 5000,
            containerHeight: 643,
            topInset: 59,
            bottomInset: 150,
            offset: 2000
        )
        XCTAssertEqual(
            policy.geometryChanged(
                from: stuck,
                to: stuck,
                now: t0,
                isUserInteracting: false,
                isProgrammaticAnimating: false,
                reduceMotion: false
            ),
            .jumpToBottom
        )

        for i in 1...ConversationScrollPolicy.maxBottomSettleRetries {
            let prev = ConversationScrollPolicy.Metrics(
                contentHeight: 5000,
                containerHeight: 643,
                topInset: 59,
                bottomInset: 150,
                offset: 2000 + Double(i - 1) * 10
            )
            let next = ConversationScrollPolicy.Metrics(
                contentHeight: 5000,
                containerHeight: 643,
                topInset: 59,
                bottomInset: 150,
                offset: 2000 + Double(i) * 10
            )
            XCTAssertEqual(
                policy.geometryChanged(
                    from: prev,
                    to: next,
                    now: t0.addingTimeInterval(Double(i) * 0.02),
                    isUserInteracting: false,
                    isProgrammaticAnimating: false,
                    reduceMotion: false
                ),
                .jumpToBottom
            )
        }

        let afterCapPrev = ConversationScrollPolicy.Metrics(
            contentHeight: 5000,
            containerHeight: 643,
            topInset: 59,
            bottomInset: 150,
            offset: 2000 + Double(ConversationScrollPolicy.maxBottomSettleRetries) * 10
        )
        let afterCapNext = ConversationScrollPolicy.Metrics(
            contentHeight: 5000,
            containerHeight: 643,
            topInset: 59,
            bottomInset: 150,
            offset: afterCapPrev.offset + 10
        )
        XCTAssertEqual(
            policy.geometryChanged(
                from: afterCapPrev,
                to: afterCapNext,
                now: t0.addingTimeInterval(0.2),
                isUserInteracting: false,
                isProgrammaticAnimating: false,
                reduceMotion: false
            ),
            .none
        )
    }

    func testNonInteractiveUpwardJumpWithoutLayoutChangeStillStopsFollowing() {
        var policy = ConversationScrollPolicy()
        let t0 = Date(timeIntervalSince1970: 13_000)

        let atBottom = ConversationScrollPolicy.Metrics(
            contentHeight: 4000,
            containerHeight: 700,
            topInset: 50,
            bottomInset: 120,
            offset: 3250
        )
        _ = policy.geometryChanged(
            from: atBottom,
            to: atBottom,
            now: t0,
            isUserInteracting: false,
            isProgrammaticAnimating: false,
            reduceMotion: false
        )

        let wheelUp = ConversationScrollPolicy.Metrics(
            contentHeight: 4000,
            containerHeight: 700,
            topInset: 50,
            bottomInset: 120,
            offset: 3150
        )
        let command = policy.geometryChanged(
            from: atBottom,
            to: wheelUp,
            now: t0.addingTimeInterval(0.05),
            isUserInteracting: false,
            isProgrammaticAnimating: false,
            reduceMotion: false
        )
        XCTAssertFalse(policy.followsLatest)
        XCTAssertEqual(command, .none)
    }

    func testSettleIfNeededJumpsOnlyWhenFollowingIdleAndOffBottom() {
        var policy = ConversationScrollPolicy()
        let t0 = Date(timeIntervalSince1970: 14_000)

        let offBottom = ConversationScrollPolicy.Metrics(
            contentHeight: 6000,
            containerHeight: 643,
            topInset: 59,
            bottomInset: 150,
            offset: 2500
        )
        _ = policy.geometryChanged(
            from: offBottom,
            to: offBottom,
            now: t0,
            isUserInteracting: false,
            isProgrammaticAnimating: false,
            reduceMotion: false
        )

        XCTAssertEqual(
            policy.settleIfNeeded(
                now: t0.addingTimeInterval(0.1),
                isUserInteracting: false,
                isProgrammaticAnimating: false,
                reduceMotion: false
            ),
            .jumpToBottom
        )

        XCTAssertEqual(
            policy.settleIfNeeded(
                now: t0.addingTimeInterval(0.1),
                isUserInteracting: true,
                isProgrammaticAnimating: false,
                reduceMotion: false
            ),
            .none
        )

        // During history prepend suppression, deferred settle must not snap back to bottom.
        policy.setHistoryPrependInProgress(true, now: t0.addingTimeInterval(0.11))
        XCTAssertEqual(
            policy.settleIfNeeded(
                now: t0.addingTimeInterval(0.12),
                isUserInteracting: false,
                isProgrammaticAnimating: false,
                reduceMotion: false
            ),
            .none
        )
    }

    func testMouseWheelUpWhileStreamingGrowthStopsFollowingImmediately() {
        var policy = ConversationScrollPolicy()
        let t0 = Date(timeIntervalSince1970: 15_000)

        let atBottom = ConversationScrollPolicy.Metrics(
            contentHeight: 2000,
            containerHeight: 700,
            topInset: 0,
            bottomInset: 100,
            offset: 1300
        )
        _ = policy.geometryChanged(
            from: atBottom,
            to: atBottom,
            now: t0,
            isUserInteracting: false,
            isProgrammaticAnimating: false,
            reduceMotion: false
        )
        XCTAssertTrue(policy.followsLatest)

        // Discrete macOS mouse wheel scrolls upward in the exact same frame streaming text grows contentHeight.
        let wheelUpDuringGrowth = ConversationScrollPolicy.Metrics(
            contentHeight: 2040,
            containerHeight: 700,
            topInset: 0,
            bottomInset: 100,
            offset: 1210
        )
        let cmd = policy.geometryChanged(
            from: atBottom,
            to: wheelUpDuringGrowth,
            now: t0.addingTimeInterval(0.06),
            isUserInteracting: false,
            isProgrammaticAnimating: false,
            reduceMotion: false
        )
        XCTAssertFalse(policy.followsLatest)
        XCTAssertEqual(cmd, .none)
    }
}
