import XCTest
@testable import MorphCore

final class SidebarStyleTests: XCTestCase {
    func testLightModeUsesHighKeyWhiteVibrancyAndSoftRecessedTones() {
        let light = MorphSidebarStyle.resolved(isDark: false)

        XCTAssertTrue(light.usesBehindWindowVibrancy)
        XCTAssertTrue(light.shouldUseVibrancy(reduceTransparency: false))
        XCTAssertFalse(light.shouldUseVibrancy(reduceTransparency: true))

        // High-key white veil (85%) composited directly over macOS `.popover` vibrancy keeps the sidebar light while
        // letting roughly 2x more behind-window desktop translucency through than the 92% veil.
        XCTAssertEqual(light.vibrancyWhiteTintOpacity, 0.85, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(light.effectiveWhiteGlassOpacity(baseMaterialOpacity: 0.55), 0.92)
        XCTAssertEqual(light.reducedTransparencyBackground, .init(hex: 0xFCFCFC))
        XCTAssertEqual(light.opaqueBackground, .init(hex: 0xFCFCFC))

        // Faint 1px divider (5.5%) and soft recessed selection (4.5%), hover (2.5%), search (3.5%).
        XCTAssertEqual(light.divider, .init(hex: 0x161616, alpha: 0.055))
        XCTAssertEqual(light.selected, .init(hex: 0x161616, alpha: 0.045))
        XCTAssertEqual(light.hover, .init(hex: 0x161616, alpha: 0.025))
        XCTAssertEqual(light.searchFill, .init(hex: 0x161616, alpha: 0.035))
        XCTAssertGreaterThan(light.selected.alpha, light.searchFill.alpha)
        XCTAssertGreaterThan(light.searchFill.alpha, light.hover.alpha)
    }

    func testDarkModePreservesPureBlackCanvasAndOpaqueGraySteps() {
        let dark = MorphSidebarStyle.resolved(isDark: true)

        XCTAssertFalse(dark.usesBehindWindowVibrancy)
        XCTAssertFalse(dark.shouldUseVibrancy(reduceTransparency: false))
        XCTAssertFalse(dark.shouldUseVibrancy(reduceTransparency: true))
        XCTAssertEqual(dark.vibrancyWhiteTintOpacity, 0.0)
        XCTAssertEqual(dark.effectiveWhiteGlassOpacity(), 1.0)
        XCTAssertEqual(dark.reducedTransparencyBackground, .init(hex: 0x000000))
        XCTAssertEqual(dark.opaqueBackground, .init(hex: 0x000000))
        XCTAssertEqual(dark.divider, .init(hex: 0xA4A4A4, alpha: 0.10))
        XCTAssertEqual(dark.selected, .init(hex: 0x262626))
        XCTAssertEqual(dark.hover, .init(hex: 0x1C1C1C))
        XCTAssertEqual(dark.searchFill, .init(hex: 0xFAFAFA, alpha: 0.04))
    }
}
