import XCTest
@testable import MorphCore

final class TextSelectionStyleTests: XCTestCase {
    func testLightModeFallbackUsesAntigravityEditorIceBlueWash() {
        let light = MorphTextSelectionStyle.resolved(isDark: false)

        XCTAssertEqual(light.textBackground, .init(hex: 0xB4D5FE, alpha: 0.40))
        XCTAssertEqual(light.terminalBackground, .init(hex: 0xB4D5FE, alpha: 0.40))

        // On pure white (#FFFFFF), rgba(180, 213, 254, 0.40) composites to #E1EEFF (225, 238, 255).
        let onWhite = light.terminalBackground.compositedOver(backgroundHex: 0xFFFFFF)
        XCTAssertEqual(onWhite.r, 225, accuracy: 1.0)
        XCTAssertEqual(onWhite.g, 238, accuracy: 1.0)
        XCTAssertEqual(onWhite.b, 255, accuracy: 1.0)

        // Keeps strong WCAG AAA legibility (> 12:1) against primary dark ink (#161616) on white and light bubbles,
        // and clears WCAG AA (> 4.5:1) against outgoing bubble text (#FAFAFA) on #161616.
        XCTAssertGreaterThan(
            light.terminalBackground.contrastRatio(foregroundHex: 0x161616, overBackgroundHex: 0xFFFFFF),
            12.0
        )
        XCTAssertGreaterThan(
            light.terminalBackground.contrastRatio(foregroundHex: 0x161616, overBackgroundHex: 0xF1F1F1),
            11.0
        )
        XCTAssertGreaterThan(
            light.terminalBackground.contrastRatio(foregroundHex: 0xFAFAFA, overBackgroundHex: 0x161616),
            4.5
        )
    }

    func testLightModePrefersChromaticSystemHighlightColor() {
        // macOS default Blue highlight (~#B3D7FF)
        let systemBlue = MorphTextSelectionStyle.SystemColorComponents(red: 0.70, green: 0.84, blue: 1.0, alpha: 1.0)
        XCTAssertFalse(MorphTextSelectionStyle.shouldUseLightFallback(
            systemColor: systemBlue,
            hasExplicitUserAccent: false,
            hasExplicitUserHighlight: false
        ))

        // User-selected Purple highlight (~#DFC7F2)
        let systemPurple = MorphTextSelectionStyle.SystemColorComponents(red: 0.87, green: 0.78, blue: 0.95, alpha: 1.0)
        XCTAssertFalse(MorphTextSelectionStyle.shouldUseLightFallback(
            systemColor: systemPurple,
            hasExplicitUserAccent: true,
            hasExplicitUserHighlight: false
        ))

        // User-selected Yellow highlight (~#FFF0A6)
        let systemYellow = MorphTextSelectionStyle.SystemColorComponents(red: 1.0, green: 0.94, blue: 0.65, alpha: 1.0)
        XCTAssertFalse(MorphTextSelectionStyle.shouldUseLightFallback(
            systemColor: systemYellow,
            hasExplicitUserAccent: false,
            hasExplicitUserHighlight: true
        ))
    }

    func testLightModeFallsBackWhenMulticolorProducesAchromaticAccentGray() {
        // Default Multicolor with monochrome AccentColor (#161616) yields neutral gray.
        let derivedGray = MorphTextSelectionStyle.SystemColorComponents(red: 0.76, green: 0.76, blue: 0.76, alpha: 1.0)
        XCTAssertTrue(MorphTextSelectionStyle.shouldUseLightFallback(
            systemColor: derivedGray,
            hasExplicitUserAccent: false,
            hasExplicitUserHighlight: false
        ))
    }

    func testLightModeHonorsExplicitGraphiteUnlessContrastIsUnreadable() {
        // User explicitly picked Graphite accent/highlight: readable light gray stays untouched.
        let readableGraphite = MorphTextSelectionStyle.SystemColorComponents(red: 0.82, green: 0.82, blue: 0.82, alpha: 1.0)
        XCTAssertFalse(MorphTextSelectionStyle.shouldUseLightFallback(
            systemColor: readableGraphite,
            hasExplicitUserAccent: true,
            hasExplicitUserHighlight: false
        ))

        // Safety net: an unreadable dark highlight over white still falls back.
        let unreadableDark = MorphTextSelectionStyle.SystemColorComponents(red: 0.20, green: 0.20, blue: 0.20, alpha: 1.0)
        XCTAssertTrue(MorphTextSelectionStyle.shouldUseLightFallback(
            systemColor: unreadableDark,
            hasExplicitUserAccent: true,
            hasExplicitUserHighlight: true
        ))
    }

    func testDarkModePreservesExistingDefaults() {
        let dark = MorphTextSelectionStyle.resolved(isDark: true)

        XCTAssertNil(dark.textBackground)
        XCTAssertEqual(dark.terminalBackground, .init(hex: 0xA4A4A4, alpha: 0.32))
    }
}
