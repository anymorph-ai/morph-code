import Foundation
import XCTest
@testable import MorphCore

final class WindowTitlebarActionTests: XCTestCase {
    func testMaximizeFillAndZoomAllResolveToZoom() {
        for value in ["Maximize", "maximize", "Fill", "fill", "Zoom", "zoom", "  Fill \n"] {
            XCTAssertEqual(
                WindowTitlebarDoubleClickAction.resolve(actionValue: value, miniaturizeOnDoubleClick: false),
                .zoom,
                "Expected .zoom for \(value)"
            )
        }
    }

    func testMinimizeResolvesToMinimize() {
        XCTAssertEqual(
            WindowTitlebarDoubleClickAction.resolve(actionValue: "Minimize", miniaturizeOnDoubleClick: false),
            .minimize
        )
        XCTAssertEqual(
            WindowTitlebarDoubleClickAction.resolve(actionValue: "minimize", miniaturizeOnDoubleClick: nil),
            .minimize
        )
    }

    func testNoneResolvesToNone() {
        XCTAssertEqual(
            WindowTitlebarDoubleClickAction.resolve(actionValue: "None", miniaturizeOnDoubleClick: true),
            .none
        )
        XCTAssertEqual(
            WindowTitlebarDoubleClickAction.resolve(actionValue: "none", miniaturizeOnDoubleClick: nil),
            .none
        )
    }

    func testMissingActionFallsBackToLegacyMiniaturizeFlagThenZoom() {
        XCTAssertEqual(
            WindowTitlebarDoubleClickAction.resolve(actionValue: nil, miniaturizeOnDoubleClick: true),
            .minimize
        )
        XCTAssertEqual(
            WindowTitlebarDoubleClickAction.resolve(actionValue: "", miniaturizeOnDoubleClick: true),
            .minimize
        )
        XCTAssertEqual(
            WindowTitlebarDoubleClickAction.resolve(actionValue: nil, miniaturizeOnDoubleClick: false),
            .zoom
        )
        XCTAssertEqual(
            WindowTitlebarDoubleClickAction.resolve(actionValue: nil, miniaturizeOnDoubleClick: nil),
            .zoom
        )
    }

    func testReadsFromInjectedUserDefaultsSuite() {
        let suiteName = "ai.anymorph.morph.tests.titlebar.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("Fill", forKey: WindowTitlebarDoubleClickAction.actionDefaultsKey)
        XCTAssertEqual(WindowTitlebarDoubleClickAction.current(defaults: defaults), .zoom)

        defaults.set("Minimize", forKey: WindowTitlebarDoubleClickAction.actionDefaultsKey)
        XCTAssertEqual(WindowTitlebarDoubleClickAction.current(defaults: defaults), .minimize)

        defaults.set("None", forKey: WindowTitlebarDoubleClickAction.actionDefaultsKey)
        XCTAssertEqual(WindowTitlebarDoubleClickAction.current(defaults: defaults), .none)

        defaults.set("", forKey: WindowTitlebarDoubleClickAction.actionDefaultsKey)
        defaults.set(true, forKey: WindowTitlebarDoubleClickAction.legacyMiniaturizeDefaultsKey)
        XCTAssertEqual(WindowTitlebarDoubleClickAction.current(defaults: defaults), .minimize)
    }
}
