import CoreGraphics
import XCTest
@testable import MorphCore

final class CodeScrollableRailSizingTests: XCTestCase {
    func testShortContentHugsNaturalHeightWithoutMaxHeightOvershoot() {
        let size = CodeScrollableRailSizing.resolvedSize(
            proposedWidth: 520,
            proposedHeight: nil,
            naturalWidth: 520,
            naturalHeight: 106,
            maxHeight: 280
        )
        XCTAssertEqual(size.width, 520, accuracy: 0.01)
        XCTAssertEqual(size.height, 106, accuracy: 0.01)
    }

    func testShortContentInsideConcreteHeightParentStillHugsNaturalHeight() {
        let size = CodeScrollableRailSizing.resolvedSize(
            proposedWidth: 520,
            proposedHeight: 500,
            naturalWidth: 520,
            naturalHeight: 90,
            maxHeight: 280
        )
        XCTAssertEqual(size.width, 520, accuracy: 0.01)
        XCTAssertEqual(size.height, 90, accuracy: 0.01)
    }

    func testOverflowingContentCapsAtMaxHeightOnFirstPass() {
        let size = CodeScrollableRailSizing.resolvedSize(
            proposedWidth: 520,
            proposedHeight: nil,
            naturalWidth: 520,
            naturalHeight: 662,
            maxHeight: 280
        )
        XCTAssertEqual(size.width, 520, accuracy: 0.01)
        XCTAssertEqual(size.height, 280, accuracy: 0.01)
    }

    func testTightParentHeightCapTakesPrecedenceOverMaxHeight() {
        let size = CodeScrollableRailSizing.resolvedSize(
            proposedWidth: 400,
            proposedHeight: 160,
            naturalWidth: 400,
            naturalHeight: 240,
            maxHeight: 280
        )
        XCTAssertEqual(size.width, 400, accuracy: 0.01)
        XCTAssertEqual(size.height, 160, accuracy: 0.01)
    }

    func testUnspecifiedWidthFallsBackToNaturalWidth() {
        let size = CodeScrollableRailSizing.resolvedSize(
            proposedWidth: nil,
            proposedHeight: nil,
            naturalWidth: 312,
            naturalHeight: 64,
            maxHeight: 280
        )
        XCTAssertEqual(size.width, 312, accuracy: 0.01)
        XCTAssertEqual(size.height, 64, accuracy: 0.01)
    }

    func testNonFiniteAndNegativeInputsAreSanitized() {
        let infNatural = CodeScrollableRailSizing.resolvedSize(
            proposedWidth: .infinity,
            proposedHeight: .infinity,
            naturalWidth: 320,
            naturalHeight: .infinity,
            maxHeight: 280
        )
        XCTAssertEqual(infNatural.width, 320, accuracy: 0.01)
        XCTAssertEqual(infNatural.height, 280, accuracy: 0.01)

        let negative = CodeScrollableRailSizing.resolvedSize(
            proposedWidth: -20,
            proposedHeight: -10,
            naturalWidth: -5,
            naturalHeight: -40,
            maxHeight: 280
        )
        XCTAssertEqual(negative.width, 0, accuracy: 0.01)
        XCTAssertEqual(negative.height, 0, accuracy: 0.01)

        let nanNatural = CodeScrollableRailSizing.resolvedSize(
            proposedWidth: 400,
            proposedHeight: nil,
            naturalWidth: .nan,
            naturalHeight: .nan,
            maxHeight: 240
        )
        XCTAssertEqual(nanNatural.width, 400, accuracy: 0.01)
        XCTAssertEqual(nanNatural.height, 240, accuracy: 0.01)
    }

    func testMonotonicToggleExpansionAtBottomKeepsFollowingWithoutBackwardJump() {
        var policy = ConversationScrollPolicy()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let container: CGFloat = 400

        // Rest at bottom of a 778pt conversation.
        let initial = ConversationScrollPolicy.Metrics(
            contentHeight: 778,
            containerHeight: container,
            offset: 378,
            distanceFromBottom: 0
        )
        _ = policy.geometryChanged(
            from: initial,
            to: initial,
            now: t0,
            isUserInteracting: false,
            isProgrammaticAnimating: false,
            reduceMotion: false
        )
        XCTAssertTrue(policy.followsLatest)

        // Single-pass toggle expansion grows monotonically from 778 -> 846 -> 876 -> 896 (no 280pt overshoot/dip).
        var currentHeight: CGFloat = 778
        var currentOffset: CGFloat = 378
        for (idx, nextHeight) in [CGFloat(846), 876, 896].enumerated() {
            let fromMetrics = ConversationScrollPolicy.Metrics(
                contentHeight: currentHeight,
                containerHeight: container,
                offset: currentOffset,
                distanceFromBottom: 0
            )
            let grownMetrics = ConversationScrollPolicy.Metrics(
                contentHeight: nextHeight,
                containerHeight: container,
                offset: currentOffset,
                distanceFromBottom: nextHeight - (currentOffset + container)
            )
            let cmd = policy.geometryChanged(
                from: fromMetrics,
                to: grownMetrics,
                now: t0.addingTimeInterval(Double(idx + 1) * 0.02),
                isUserInteracting: false,
                isProgrammaticAnimating: false,
                reduceMotion: false
            )
            XCTAssertEqual(cmd, .jumpToBottom)
            XCTAssertTrue(policy.followsLatest)
            let nextOffset = nextHeight - container
            XCTAssertGreaterThan(nextOffset, currentOffset)
            currentHeight = nextHeight
            currentOffset = nextOffset
        }
    }
}
