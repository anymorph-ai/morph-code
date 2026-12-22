import XCTest
@testable import MorphCore

final class ChromeStyleTests: XCTestCase {
    func testLightModeEffortDialUsesSlimStepScaledCharcoalAndLeadsWithNeedle() {
        let light = MorphChromeStyle.resolved(isDark: false)
        let dial = light.effortDial

        // Slimmer arc and hub than the heavy 7.5pt / 11pt pure-black dial.
        XCTAssertEqual(dial.arcLineWidth, 5.75, accuracy: 0.001)
        XCTAssertEqual(dial.hubDiameter, 8.5, accuracy: 0.001)
        XCTAssertEqual(dial.hubCenterDiameter, 3.5, accuracy: 0.001)

        // Step-scaled active arc stays charcoal (36%-74%), never pure 100% black, and grows monotonically.
        let low = dial.activeArcOpacity(progress: 0.0)
        let mid = dial.activeArcOpacity(progress: 0.5)
        let max = dial.activeArcOpacity(progress: 1.0)
        XCTAssertEqual(low, 0.36, accuracy: 0.001)
        XCTAssertEqual(mid, 0.55, accuracy: 0.001)
        XCTAssertEqual(max, 0.74, accuracy: 0.001)
        XCTAssertLessThan(low, mid)
        XCTAssertLessThan(mid, max)
        XCTAssertLessThan(max, dial.needleOpacity)
        XCTAssertLessThan(dial.needleOpacity, 0.90)

        // Out-of-bounds progress clamps safely.
        XCTAssertEqual(dial.activeArcOpacity(progress: -0.5), low, accuracy: 0.001)
        XCTAssertEqual(dial.activeArcOpacity(progress: 2.0), max, accuracy: 0.001)

        // Recessed track, ticks, and stop dots stay well below the active arc.
        XCTAssertLessThan(dial.trackOpacity, 0.12)
        XCTAssertLessThan(dial.minorTickOpacity, dial.majorTickOpacity)
        XCTAssertLessThan(dial.majorTickOpacity, dial.litDotOpacity)
        XCTAssertLessThan(dial.unlitDotOpacity, dial.litDotOpacity)
        XCTAssertLessThan(dial.litDotOpacity, 0.55)
    }

    func testDarkModeEffortDialKeepsReadableHierarchyOnDarkMenuSurface() {
        let dark = MorphChromeStyle.resolved(isDark: true)
        let dial = dark.effortDial

        let low = dial.activeArcOpacity(progress: 0.0)
        let max = dial.activeArcOpacity(progress: 1.0)
        XCTAssertEqual(low, 0.48, accuracy: 0.001)
        XCTAssertEqual(max, 0.86, accuracy: 0.001)
        XCTAssertGreaterThan(dial.needleOpacity, max)
        XCTAssertGreaterThan(low, dial.trackOpacity)
    }

    func testComposerControlAndEffortIconAttenuation() {
        let light = MorphChromeStyle.resolved(isDark: false)
        let dark = MorphChromeStyle.resolved(isDark: true)

        XCTAssertEqual(light.composer.brandGlyphOpacity, 0.85, accuracy: 0.001)
        XCTAssertEqual(dark.composer.brandGlyphOpacity, 0.90, accuracy: 0.001)

        // Keep the slim strokes, but draw the active arc at the needle's full opacity.
        XCTAssertEqual(light.composer.effortIconTrackLineWidth, 1.5, accuracy: 0.001)
        XCTAssertEqual(light.composer.effortIconActiveArcLineWidth, 1.65, accuracy: 0.001)
        XCTAssertEqual(light.composer.effortIconNeedleLineWidth, 1.35, accuracy: 0.001)
        XCTAssertEqual(light.composer.effortIconHubDiameter, 2.5, accuracy: 0.001)
        XCTAssertEqual(light.composer.contextRingLineWidth, 1.5, accuracy: 0.001)
        XCTAssertEqual(dark.composer.contextRingLineWidth, 1.4, accuracy: 0.001)
        XCTAssertLessThan(light.composer.contextRingLineWidth, 2.0)
        XCTAssertLessThan(dark.composer.contextRingLineWidth, light.composer.contextRingLineWidth)
        for composer in [light.composer, dark.composer] {
            XCTAssertEqual(composer.effortIconActiveArcOpacity, 1.0)
            XCTAssertLessThan(composer.effortIconTrackOpacity, composer.effortIconActiveArcOpacity)
        }
    }

    func testLightModePrimaryTabUsesFlatSidebarSelectedPlateAndSoftenedOutlineInk() {
        let light = MorphChromeStyle.resolved(isDark: false).primaryTab
        let sidebarSelected = MorphSidebarStyle.resolved(isDark: false).selected

        XCTAssertFalse(light.usesFilledSymbol)
        XCTAssertEqual(light.plateFill, .init(hex: sidebarSelected.hex, alpha: sidebarSelected.alpha))
        XCTAssertEqual(light.plateFill, .init(hex: 0x161616, alpha: 0.045))
        XCTAssertNil(light.plateStroke)
        XCTAssertEqual(light.plateShadowOpacity, 0.0, accuracy: 0.001)

        // Selected ink softens pure #161616 while still clearing WCAG AAA (> 7:1) over the light gray plate
        // composited on both the sidebar (#FCFCFC -> ~#F2F2F2) and white phone header (#FFFFFF -> ~#F5F5F5).
        XCTAssertEqual(light.selectedInk, .init(hex: 0x161616, alpha: 0.82))
        XCTAssertEqual(light.selectedSolidMarkInk, .init(hex: 0x161616, alpha: 0.78))
        XCTAssertLessThan(light.selectedSolidMarkInk.alpha, light.selectedInk.alpha)
        for plateBackgroundHex: UInt32 in [0xF2F2F2, 0xF5F5F5] {
            XCTAssertGreaterThan(light.selectedInk.contrastRatio(overBackgroundHex: plateBackgroundHex), 7.0)
            XCTAssertGreaterThan(light.selectedSolidMarkInk.contrastRatio(overBackgroundHex: plateBackgroundHex), 7.0)
        }
    }

    func testDarkModePrimaryTabPreservesOpaqueSelectedPlateAndCrispWhiteInk() {
        let dark = MorphChromeStyle.resolved(isDark: true).primaryTab
        let sidebarSelected = MorphSidebarStyle.resolved(isDark: true).selected

        XCTAssertFalse(dark.usesFilledSymbol)
        XCTAssertEqual(dark.plateFill, .init(hex: sidebarSelected.hex, alpha: sidebarSelected.alpha))
        XCTAssertEqual(dark.plateFill, .init(hex: 0x262626))
        XCTAssertNil(dark.plateStroke)
        XCTAssertEqual(dark.plateShadowOpacity, 0.0, accuracy: 0.001)
        XCTAssertEqual(dark.selectedInk, .init(hex: 0xFAFAFA, alpha: 1.0))
        XCTAssertEqual(dark.selectedSolidMarkInk, .init(hex: 0xFAFAFA, alpha: 1.0))
        XCTAssertGreaterThan(dark.selectedInk.contrastRatio(overBackgroundHex: 0x262626), 12.0)
    }

    func testLucideIconStrokeNormalizes24pxViewBoxAndCalibratesForLightAndDark() {
        let light = MorphChromeStyle.resolved(isDark: false).lucideIcon
        let dark = MorphChromeStyle.resolved(isDark: true).lucideIcon

        XCTAssertEqual(light.strokeWidth, 1.80, accuracy: 0.001)
        XCTAssertEqual(light.minLineWidth, 1.0, accuracy: 0.001)
        XCTAssertEqual(light.closedFolderFillOpacity, 0.16, accuracy: 0.001)

        // Dark mode uses a slightly slimmer stroke to counter white-on-black halation.
        XCTAssertEqual(dark.strokeWidth, 1.68, accuracy: 0.001)
        XCTAssertEqual(dark.minLineWidth, 0.95, accuracy: 0.001)
        XCTAssertEqual(dark.closedFolderFillOpacity, 0.20, accuracy: 0.001)
        XCTAssertLessThan(dark.strokeWidth, light.strokeWidth)
        XCTAssertLessThan(dark.minLineWidth, light.minLineWidth)

        // 15pt folder and 14pt turn action icons match SF Symbols .regular (~1.0-1.15pt) instead of 1.50pt.
        XCTAssertEqual(light.resolvedLineWidth(forSize: 15), 1.125, accuracy: 0.001)
        XCTAssertEqual(light.resolvedLineWidth(forSize: 14), 1.05, accuracy: 0.001)
        XCTAssertEqual(dark.resolvedLineWidth(forSize: 15), 1.05, accuracy: 0.001)
        XCTAssertEqual(dark.resolvedLineWidth(forSize: 14), 0.98, accuracy: 0.001)

        // Smaller 11-13pt icons clamp at the optical floor so strokes stay crisp on 2x displays.
        for smallSize in [0.0, -4.0, 11.0, 12.0, 13.0] {
            XCTAssertEqual(light.resolvedLineWidth(forSize: smallSize), light.minLineWidth, accuracy: 0.001)
            XCTAssertEqual(dark.resolvedLineWidth(forSize: smallSize), dark.minLineWidth, accuracy: 0.001)
        }

        // Explicit 24x24 strokeWidth override scales cleanly without the legacy 24/15 inflation.
        XCTAssertEqual(light.resolvedLineWidth(forSize: 15, strokeWidthOverride: 2.0), 1.25, accuracy: 0.001)
        XCTAssertEqual(light.resolvedLineWidth(forSize: 24, strokeWidthOverride: 1.75), 1.75, accuracy: 0.001)
    }

    func testSurfaceBackingAddsBlurOnlyWhenOverlappingContentAndHonorsReduceTransparency() {
        XCTAssertEqual(
            MorphChromeStyle.resolveSurfaceBacking(overlapsContent: false, reduceTransparency: false),
            .translucentSurface
        )
        XCTAssertEqual(
            MorphChromeStyle.resolveSurfaceBacking(overlapsContent: false, reduceTransparency: true),
            .translucentSurface
        )
        XCTAssertEqual(
            MorphChromeStyle.resolveSurfaceBacking(overlapsContent: true, reduceTransparency: false),
            .blurredSurface
        )
        XCTAssertEqual(
            MorphChromeStyle.resolveSurfaceBacking(overlapsContent: true, reduceTransparency: true),
            .opaqueSurface
        )

        XCTAssertEqual(MorphChromeStyle.surfaceBlurCanvasVeilOpacity(isDark: false), 0.70, accuracy: 0.001)
        XCTAssertEqual(MorphChromeStyle.surfaceBlurCanvasVeilOpacity(isDark: true), 0.45, accuracy: 0.001)
        XCTAssertGreaterThan(
            MorphChromeStyle.surfaceBlurCanvasVeilOpacity(isDark: false),
            MorphChromeStyle.surfaceBlurCanvasVeilOpacity(isDark: true)
        )
    }

    func testComposerActionBarHorizontalPaddingProvidesBreathingRoomInsideCard() {
        let light = MorphChromeStyle.resolved(isDark: false).composer
        let dark = MorphChromeStyle.resolved(isDark: true).composer

        XCTAssertEqual(light.actionBarHorizontalPadding, 12, accuracy: 0.001)
        XCTAssertEqual(dark.actionBarHorizontalPadding, 12, accuracy: 0.001)
        XCTAssertGreaterThan(light.actionBarHorizontalPadding, 8)
    }
}
