import XCTest
@testable import MorphCore

final class MacTrafficLightLayoutTests: XCTestCase {
    func testCentersVerticallyInDefaultHeaderOnTahoeMetrics() {
        let buttons = [
            MacTrafficLightLayout.ButtonMetric(nativeOriginX: 9, width: 14, height: 14),
            MacTrafficLightLayout.ButtonMetric(nativeOriginX: 32, width: 14, height: 14),
            MacTrafficLightLayout.ButtonMetric(nativeOriginX: 55, width: 14, height: 14),
        ]

        let result = MacTrafficLightLayout.resolve(
            headerHeight: 40,
            titlebarHeight: 32,
            titlebarIsFlipped: false,
            buttons: buttons
        )

        XCTAssertEqual(
            result,
            MacTrafficLightLayout.Result(
                origins: [
                    .init(x: 13, y: 5),
                    .init(x: 36, y: 5),
                    .init(x: 59, y: 5),
                ],
                leadingInset: 13,
                topInset: 13,
                trailingEdge: 73
            )
        )
        XCTAssertLessThan(result!.trailingEdge, MacTrafficLightLayout.defaultReservedLeadingWidth)
    }

    func testCentersVerticallyInDefaultHeaderOnSequoiaMetrics() {
        let buttons = [
            MacTrafficLightLayout.ButtonMetric(nativeOriginX: 7, width: 12, height: 12),
            MacTrafficLightLayout.ButtonMetric(nativeOriginX: 27, width: 12, height: 12),
            MacTrafficLightLayout.ButtonMetric(nativeOriginX: 47, width: 12, height: 12),
        ]

        let result = MacTrafficLightLayout.resolve(
            headerHeight: 40,
            titlebarHeight: 28,
            titlebarIsFlipped: false,
            buttons: buttons
        )

        XCTAssertEqual(
            result,
            MacTrafficLightLayout.Result(
                origins: [
                    .init(x: 14, y: 2),
                    .init(x: 34, y: 2),
                    .init(x: 54, y: 2),
                ],
                leadingInset: 14,
                topInset: 14,
                trailingEdge: 66
            )
        )
    }

    func testSupportsFlippedTitlebarCoordinates() {
        let buttons = [
            MacTrafficLightLayout.ButtonMetric(nativeOriginX: 9, width: 14, height: 14),
            MacTrafficLightLayout.ButtonMetric(nativeOriginX: 32, width: 14, height: 14),
            MacTrafficLightLayout.ButtonMetric(nativeOriginX: 55, width: 14, height: 14),
        ]

        let result = MacTrafficLightLayout.resolve(
            headerHeight: 40,
            titlebarHeight: 32,
            titlebarIsFlipped: true,
            buttons: buttons
        )

        XCTAssertEqual(
            result?.origins,
            [
                .init(x: 13, y: 13),
                .init(x: 36, y: 13),
                .init(x: 59, y: 13),
            ]
        )
    }

    func testClampsTopInsetWithinTitlebarBoundsWhenHeaderExceedsTitlebar() {
        let buttons = [
            MacTrafficLightLayout.ButtonMetric(nativeOriginX: 9, width: 14, height: 14),
        ]

        let result = MacTrafficLightLayout.resolve(
            headerHeight: 60,
            titlebarHeight: 32,
            titlebarIsFlipped: false,
            buttons: buttons
        )

        XCTAssertEqual(result?.topInset, 18)
        XCTAssertEqual(result?.leadingInset, 18)
        XCTAssertEqual(result?.origins, [.init(x: 18, y: 0)])
    }

    func testRespectsLeadingInsetOverride() {
        let buttons = [
            MacTrafficLightLayout.ButtonMetric(nativeOriginX: 9, width: 14, height: 14),
            MacTrafficLightLayout.ButtonMetric(nativeOriginX: 32, width: 14, height: 14),
        ]

        let result = MacTrafficLightLayout.resolve(
            headerHeight: 40,
            titlebarHeight: 32,
            titlebarIsFlipped: false,
            buttons: buttons,
            leadingInsetOverride: 16
        )

        XCTAssertEqual(result?.leadingInset, 16)
        XCTAssertEqual(result?.topInset, 13)
        XCTAssertEqual(result?.origins, [.init(x: 16, y: 5), .init(x: 39, y: 5)])
        XCTAssertEqual(result?.trailingEdge, 53)
    }

    func testReturnsNilInFullScreenOrInvalidInputs() {
        let buttons = [
            MacTrafficLightLayout.ButtonMetric(nativeOriginX: 9, width: 14, height: 14),
        ]

        XCTAssertNil(
            MacTrafficLightLayout.resolve(
                headerHeight: 40,
                titlebarHeight: 32,
                titlebarIsFlipped: false,
                buttons: buttons,
                isFullScreen: true
            )
        )
        XCTAssertNil(
            MacTrafficLightLayout.resolve(
                headerHeight: 40,
                titlebarHeight: 32,
                titlebarIsFlipped: false,
                buttons: []
            )
        )
        XCTAssertNil(
            MacTrafficLightLayout.resolve(
                headerHeight: 0,
                titlebarHeight: 32,
                titlebarIsFlipped: false,
                buttons: buttons
            )
        )
        XCTAssertNil(
            MacTrafficLightLayout.resolve(
                headerHeight: 40,
                titlebarHeight: 0,
                titlebarIsFlipped: false,
                buttons: buttons
            )
        )
    }
}
