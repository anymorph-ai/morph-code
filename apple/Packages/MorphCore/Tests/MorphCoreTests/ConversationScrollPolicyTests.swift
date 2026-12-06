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
}
