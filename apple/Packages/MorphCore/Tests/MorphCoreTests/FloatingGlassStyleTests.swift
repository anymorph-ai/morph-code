import XCTest
@testable import MorphCore

final class FloatingGlassStyleTests: XCTestCase {
    func testBackingResolutionHonorsReduceTransparencyAndOSCapability() {
        XCTAssertEqual(
            MorphFloatingGlassStyle.resolveBacking(supportsNativeLiquidGlass: true, reduceTransparency: false),
            .nativeLiquidGlass
        )
        XCTAssertEqual(
            MorphFloatingGlassStyle.resolveBacking(supportsNativeLiquidGlass: true, reduceTransparency: true),
            .opaqueFallback
        )
        XCTAssertEqual(
            MorphFloatingGlassStyle.resolveBacking(supportsNativeLiquidGlass: false, reduceTransparency: false),
            .vibrancyMaterial
        )
        XCTAssertEqual(
            MorphFloatingGlassStyle.resolveBacking(supportsNativeLiquidGlass: false, reduceTransparency: true),
            .opaqueFallback
        )
    }

    func testVariantGlassTraitsSeparateInteractiveAndMediaClearModes() {
        XCTAssertTrue(MorphFloatingGlassStyle.usesInteractiveGlass(for: .control))
        XCTAssertTrue(MorphFloatingGlassStyle.usesInteractiveGlass(for: .mediaControl))
        XCTAssertFalse(MorphFloatingGlassStyle.usesInteractiveGlass(for: .capsule))
        XCTAssertFalse(MorphFloatingGlassStyle.usesInteractiveGlass(for: .popover))

        XCTAssertTrue(MorphFloatingGlassStyle.usesClearGlass(for: .mediaControl))
        XCTAssertFalse(MorphFloatingGlassStyle.usesClearGlass(for: .control))
        XCTAssertFalse(MorphFloatingGlassStyle.usesClearGlass(for: .capsule))
        XCTAssertFalse(MorphFloatingGlassStyle.usesClearGlass(for: .popover))
    }

    func testLightAndDarkGlassTokensKeepMonochromeHierarchy() {
        let light = MorphFloatingGlassStyle.resolved(isDark: false)
        let dark = MorphFloatingGlassStyle.resolved(isDark: true)

        XCTAssertGreaterThan(light.pillPressedFill.alpha, light.pillHoverFill.alpha)
        XCTAssertGreaterThan(dark.pillPressedFill.alpha, dark.pillHoverFill.alpha)
        XCTAssertEqual(light.pillHoverFill.hex, 0x161616)
        XCTAssertEqual(dark.pillHoverFill.hex, 0xFAFAFA)
        XCTAssertEqual(light.reducedTransparencySurface, .init(hex: 0xFFFFFF))
        XCTAssertEqual(dark.reducedTransparencySurface, .init(hex: 0x161616))
        XCTAssertEqual(light.nativePanelTint.hex, 0xFFFFFF)
        XCTAssertGreaterThanOrEqual(light.nativePanelTint.alpha, 0.75)
        XCTAssertEqual(dark.nativePanelTint.hex, 0x0C0C0E)
        XCTAssertGreaterThanOrEqual(dark.nativePanelTint.alpha, 0.60)
        XCTAssertEqual(light.popoverCornerRadius, 14)
        XCTAssertEqual(dark.popoverCornerRadius, 14)
    }

    func testLightModeNativeSurfaceWashBrightensRegularGlassWhilePreservingMediaAndDarkMode() {
        let light = MorphFloatingGlassStyle.resolved(isDark: false)
        let dark = MorphFloatingGlassStyle.resolved(isDark: true)

        for variant in [MorphFloatingGlassStyle.Variant.control, .capsule, .popover] {
            let wash = light.nativeSurfaceWash(for: variant)
            XCTAssertNotNil(wash)
            XCTAssertEqual(wash?.hex, 0xFFFFFF)
            XCTAssertGreaterThanOrEqual(wash?.alpha ?? 0, 0.70)
            XCTAssertLessThan(wash?.alpha ?? 1, 0.90)
            XCTAssertNil(dark.nativeSurfaceWash(for: variant))
        }

        XCTAssertNil(light.nativeSurfaceWash(for: .mediaControl))
        XCTAssertNil(dark.nativeSurfaceWash(for: .mediaControl))
        XCTAssertGreaterThanOrEqual(light.fallbackTint.alpha, 0.80)
    }

    func testLightModeNativeEdgeSofteningMatchesOverviewWhilePreservingDarkMediaAndReducedTransparency() {
        let light = MorphFloatingGlassStyle.resolved(isDark: false)
        let dark = MorphFloatingGlassStyle.resolved(isDark: true)

        for variant in [MorphFloatingGlassStyle.Variant.control, .capsule, .popover] {
            let softening = light.nativeEdgeSoftening(for: variant)
            XCTAssertNotNil(softening)
            XCTAssertEqual(softening?.edgeVeil.hex, 0xFFFFFF)
            XCTAssertGreaterThanOrEqual(softening?.edgeVeil.alpha ?? 0, 0.80)
            XCTAssertGreaterThan(softening?.edgeVeilLineWidth ?? 0, 1.0)
            XCTAssertEqual(softening?.stroke.hex, 0xA4A4A4)
            XCTAssertGreaterThanOrEqual(softening?.stroke.alpha ?? 0, 0.10)
            XCTAssertLessThanOrEqual(softening?.stroke.alpha ?? 1, 0.16)
            XCTAssertEqual(softening?.strokeLineWidth ?? 0, 1.0, accuracy: 0.001)
            XCTAssertGreaterThan(softening?.shadowOpacity ?? 0, 0.03)
            XCTAssertLessThanOrEqual(softening?.shadowOpacity ?? 1, 0.08)
            XCTAssertGreaterThanOrEqual(softening?.panelShadowInset ?? 0, 24)
            XCTAssertNil(dark.nativeEdgeSoftening(for: variant))
        }

        XCTAssertNil(light.nativeEdgeSoftening(for: .mediaControl))
        XCTAssertNil(dark.nativeEdgeSoftening(for: .mediaControl))

        // Light standalone panels replace WindowServer's harsh dark shadow rim with a padded custom soft shadow
        // in translucent modes, while dark mode and Reduce Transparency keep native window shadows (inset 0).
        XCTAssertGreaterThanOrEqual(light.panelShadowInset(for: .nativeLiquidGlass), 24)
        XCTAssertGreaterThanOrEqual(light.panelShadowInset(for: .vibrancyMaterial), 24)
        XCTAssertEqual(light.panelShadowInset(for: .opaqueFallback), 0)
        XCTAssertEqual(dark.panelShadowInset(for: .nativeLiquidGlass), 0)
        XCTAssertEqual(dark.panelShadowInset(for: .vibrancyMaterial), 0)
        XCTAssertEqual(dark.panelShadowInset(for: .opaqueFallback), 0)

        // Legacy vibrancy fallback in light mode also uses the soft Overview-aligned neutral hairline.
        XCTAssertEqual(light.fallbackStroke.hex, 0xA4A4A4)
        XCTAssertLessThanOrEqual(light.fallbackStroke.alpha, 0.18)
    }

    func testNativeMenuFormattingNormalizesSectionsBadgesSubtitlesAndSingleLines() {
        XCTAssertEqual(MorphNativeMenuFormatting.sectionTitle("Best", status: nil), "Best")
        XCTAssertEqual(MorphNativeMenuFormatting.sectionTitle("Best", status: "   "), "Best")
        XCTAssertEqual(
            MorphNativeMenuFormatting.sectionTitle("Claude", status: "Weekly quota reached"),
            "Claude · Weekly quota reached"
        )

        XCTAssertNil(MorphNativeMenuFormatting.badgeText(tag: nil, trailing: nil))
        XCTAssertEqual(MorphNativeMenuFormatting.badgeText(tag: "Recommended", trailing: nil), "Recommended")
        XCTAssertEqual(MorphNativeMenuFormatting.badgeText(tag: nil, trailing: "High"), "High")
        XCTAssertEqual(MorphNativeMenuFormatting.badgeText(tag: "Recommended", trailing: "High"), "Recommended · High")
        XCTAssertEqual(MorphNativeMenuFormatting.badgeText(tag: "High", trailing: "High"), "High")

        XCTAssertNil(MorphNativeMenuFormatting.iosSubtitle(subtitle: nil, tag: nil, trailing: nil))
        XCTAssertEqual(
            MorphNativeMenuFormatting.iosSubtitle(subtitle: "Balanced default model", tag: nil, trailing: nil),
            "Balanced default model"
        )
        XCTAssertEqual(
            MorphNativeMenuFormatting.iosSubtitle(subtitle: nil, tag: "Recommended", trailing: nil),
            "Recommended"
        )
        XCTAssertEqual(
            MorphNativeMenuFormatting.iosSubtitle(subtitle: "Fast coding", tag: "Recommended", trailing: "⌘2"),
            "Recommended · ⌘2 · Fast coding"
        )

        XCTAssertEqual(
            MorphNativeMenuFormatting.singleLine("First line\nSecond line", limit: 40),
            "First line"
        )
        XCTAssertEqual(
            MorphNativeMenuFormatting.singleLine("1234567890", limit: 6),
            "12345…"
        )
        XCTAssertEqual(
            MorphNativeMenuFormatting.singleLine("  Trimmed  ", limit: 40),
            "Trimmed"
        )
    }

    func testQuoteBarOptionASpecification() {
        let spec = MorphQuoteBarStyle.standard

        XCTAssertEqual(spec.height, 30)
        XCTAssertEqual(spec.cornerRadius, 15)
        XCTAssertEqual(spec.outerInset, 3)
        XCTAssertEqual(spec.innerPillCornerRadius, 12)
        XCTAssertFalse(spec.showsInlineShortcuts)
        XCTAssertLessThan(spec.dividerHeight, spec.height)
        XCTAssertEqual(MorphQuoteBarStyle.symbolName(for: .quote), "quote.opening")
        XCTAssertEqual(MorphQuoteBarStyle.symbolName(for: .sideChat), "bubble.left.and.bubble.right")
        XCTAssertEqual(MorphQuoteBarStyle.shortcutHint(for: .quote), "⌘L")
        XCTAssertEqual(MorphQuoteBarStyle.shortcutHint(for: .sideChat), "⇧⌘L")
        XCTAssertEqual(MorphQuoteBarStyle.tooltipText(label: "Quote", for: .quote), "Quote  ⌘L")
        XCTAssertEqual(MorphQuoteBarStyle.tooltipText(label: "Ask in Side Chat", for: .sideChat), "Ask in Side Chat  ⇧⌘L")
        XCTAssertEqual(spec.appearAnimationDuration(reduceMotion: false), 0.12, accuracy: 0.0001)
        XCTAssertEqual(spec.appearAnimationDuration(reduceMotion: true), 0)
    }

    func testPhoneStatusBarFadeHidesWithoutTopStatusBarOrOnVerticalBar() {
        XCTAssertEqual(
            MorphPhoneStatusBarFade.resolve(rawTopSafeArea: 0, hasVerticalBar: false),
            .hidden
        )
        XCTAssertFalse(MorphPhoneStatusBarFade.resolve(rawTopSafeArea: -4, hasVerticalBar: false).isVisible)
        XCTAssertFalse(
            MorphPhoneStatusBarFade.resolve(rawTopSafeArea: 0, hasVerticalBar: false, opaqueFallback: true).isVisible
        )
        XCTAssertEqual(
            MorphPhoneStatusBarFade.resolve(rawTopSafeArea: 24, hasVerticalBar: true),
            .hidden
        )
        XCTAssertEqual(
            MorphPhoneStatusBarFade.resolve(rawTopSafeArea: 59, hasVerticalBar: true),
            .hidden
        )
        XCTAssertEqual(
            MorphPhoneStatusBarFade.resolve(rawTopSafeArea: 59, hasVerticalBar: true, opaqueFallback: true),
            .hidden
        )
    }

    func testPhoneStatusBarFadeResolvesSingleTranslucentFadeWithoutOpaqueBand() {
        let dynamicIsland = MorphPhoneStatusBarFade.resolve(rawTopSafeArea: 59, hasVerticalBar: false)
        XCTAssertTrue(dynamicIsland.isVisible)
        XCTAssertFalse(dynamicIsland.isOpaqueFallback)
        XCTAssertEqual(dynamicIsland.totalHeight, 65, accuracy: 0.0001)
        // Must end well before the center/body of the 40pt floating header controls (59 + 2 .. 59 + 42).
        XCTAssertLessThan(dynamicIsland.totalHeight, 59 + 12)
        XCTAssertEqual(dynamicIsland.stops.first?.location, 0.0)
        // Top rim stays translucent (< 1.0) so scrolled text dissolves smoothly without a 100% opaque top plate.
        XCTAssertEqual(dynamicIsland.opacity(atY: 0), 0.92, accuracy: 0.0001)
        XCTAssertLessThan(dynamicIsland.opacity(atY: 0), 0.96)
        XCTAssertEqual(dynamicIsland.stops.last, MorphPhoneStatusBarFade.Stop(opacity: 0.0, location: 1.0))

        // Stops stay strictly ordered and strictly decreasing in opacity (no flat opaque plateau).
        for (prev, next) in zip(dynamicIsland.stops, dynamicIsland.stops.dropFirst()) {
            XCTAssertGreaterThan(next.location, prev.location)
            XCTAssertLessThan(next.opacity, prev.opacity)
        }

        // Status-bar glyph band (~26pt) stays softly veiled for legibility while remaining clearly translucent.
        let glyphBandOpacity = dynamicIsland.opacity(atY: 59 * 0.45)
        XCTAssertGreaterThanOrEqual(glyphBandOpacity, 0.80)
        XCTAssertLessThanOrEqual(glyphBandOpacity, 0.88)

        // Lower status-bar zone opens smoothly well before the floating glass header controls begin at y = 61pt.
        let lowerStatusOpacity = dynamicIsland.opacity(atY: 59 * 0.72)
        XCTAssertGreaterThanOrEqual(lowerStatusOpacity, 0.48)
        XCTAssertLessThanOrEqual(lowerStatusOpacity, 0.62)

        let safeAreaEdgeOpacity = dynamicIsland.opacity(atY: 59)
        XCTAssertGreaterThanOrEqual(safeAreaEdgeOpacity, 0.12)
        XCTAssertLessThanOrEqual(safeAreaEdgeOpacity, 0.22)
        XCTAssertEqual(dynamicIsland.opacity(atY: 65), 0.0, accuracy: 0.0001)
    }

    func testPhoneStatusBarFadeScalesProportionallyForCompactStatusBars() {
        let compactSE = MorphPhoneStatusBarFade.resolve(rawTopSafeArea: 20, hasVerticalBar: false)
        XCTAssertTrue(compactSE.isVisible)
        XCTAssertFalse(compactSE.isOpaqueFallback)
        XCTAssertEqual(compactSE.totalHeight, 26, accuracy: 0.0001)
        XCTAssertLessThan(compactSE.opacity(atY: 0), 0.96)
        XCTAssertGreaterThan(compactSE.opacity(atY: 20 * 0.45), compactSE.opacity(atY: 20 * 0.72))
        XCTAssertGreaterThan(compactSE.opacity(atY: 20 * 0.72), compactSE.opacity(atY: 20))
        XCTAssertEqual(compactSE.opacity(atY: 26), 0.0, accuracy: 0.0001)
    }

    func testPhoneStatusBarFadeFallsBackToOpaquePlateForReduceTransparency() {
        let fallback = MorphPhoneStatusBarFade.resolve(
            rawTopSafeArea: 59,
            hasVerticalBar: false,
            opaqueFallback: true
        )
        XCTAssertTrue(fallback.isVisible)
        XCTAssertTrue(fallback.isOpaqueFallback)
        XCTAssertEqual(fallback.totalHeight, 59, accuracy: 0.0001)
        XCTAssertEqual(fallback.opacity(atY: 0), 1.0, accuracy: 0.0001)
        XCTAssertEqual(fallback.opacity(atY: 59), 1.0, accuracy: 0.0001)
    }

    func testPhoneStatusBarFadeHandlesZeroOrNegativeFeather() {
        let zero = MorphPhoneStatusBarFade.resolve(
            rawTopSafeArea: 59,
            hasVerticalBar: false,
            featherBelowSafeArea: 0
        )
        let negative = MorphPhoneStatusBarFade.resolve(
            rawTopSafeArea: 59,
            hasVerticalBar: false,
            featherBelowSafeArea: -6
        )
        XCTAssertEqual(zero, negative)
        XCTAssertEqual(zero.totalHeight, 59, accuracy: 0.0001)
        XCTAssertEqual(zero.stops.first, MorphPhoneStatusBarFade.Stop(opacity: 0.92, location: 0.0))
        XCTAssertEqual(zero.stops.last, MorphPhoneStatusBarFade.Stop(opacity: 0.0, location: 1.0))
        for (prev, next) in zip(zero.stops, zero.stops.dropFirst()) {
            XCTAssertGreaterThan(next.location, prev.location)
            XCTAssertLessThan(next.opacity, prev.opacity)
        }
    }

    func testMacHeaderFadeHidesWithoutPositiveHeaderHeight() {
        XCTAssertEqual(MorphMacHeaderFade.resolve(headerHeight: 0), .hidden)
        XCTAssertEqual(MorphMacHeaderFade.resolve(headerHeight: -10), .hidden)
        XCTAssertFalse(MorphMacHeaderFade.resolve(headerHeight: 0, opaqueFallback: true).isVisible)
    }

    func testMacHeaderFadeResolvesSingleTranslucentCodexStyleFadeWithoutOpaqueBand() {
        let fade = MorphMacHeaderFade.resolve()
        XCTAssertTrue(fade.isVisible)
        XCTAssertFalse(fade.isOpaqueFallback)
        XCTAssertFalse(fade.showsBottomHairline)
        XCTAssertEqual(MorphMacHeaderFade.defaultFeatherBelowHeader, 10, accuracy: 0.0001)
        XCTAssertEqual(
            fade.totalHeight,
            MacTrafficLightLayout.defaultHeaderHeight + MorphMacHeaderFade.defaultFeatherBelowHeader,
            accuracy: 0.0001
        )
        XCTAssertEqual(fade.stops.first?.location, 0.0)
        // Top rim stays translucent (< 1.0) so scrolled text dissolves cleanly without an opaque bar behind the fade.
        XCTAssertEqual(fade.opacity(atY: 0), 0.94, accuracy: 0.0001)
        XCTAssertLessThan(fade.opacity(atY: 0), 0.97)
        XCTAssertEqual(fade.stops.last, MorphMacHeaderFade.Stop(opacity: 0.0, location: 1.0))

        for (prev, next) in zip(fade.stops, fade.stops.dropFirst()) {
            XCTAssertGreaterThan(next.location, prev.location)
            XCTAssertLessThan(next.opacity, prev.opacity)
        }

        // Title and button glyph band (y = 16..26pt) stays softly veiled (~78..90%) so long headers never clash with
        // scrolled bubbles while remaining clearly translucent throughout.
        let titleMidOpacity = fade.opacity(atY: MacTrafficLightLayout.defaultHeaderHeight * 0.5)
        XCTAssertGreaterThanOrEqual(titleMidOpacity, 0.80)
        XCTAssertLessThanOrEqual(titleMidOpacity, 0.88)

        // Lower header transitions smoothly into the reveal zone, and the 10pt feather finishes at 50pt.
        let headerBottomOpacity = fade.opacity(atY: MacTrafficLightLayout.defaultHeaderHeight)
        XCTAssertGreaterThanOrEqual(headerBottomOpacity, 0.24)
        XCTAssertLessThanOrEqual(headerBottomOpacity, 0.36)

        let tailMidOpacity = fade.opacity(atY: MacTrafficLightLayout.defaultHeaderHeight + 5)
        XCTAssertGreaterThan(tailMidOpacity, 0.04)
        XCTAssertLessThanOrEqual(tailMidOpacity, 0.16)
        XCTAssertEqual(fade.opacity(atY: 50), 0.0, accuracy: 0.0001)
    }

    func testMacHeaderFadeFallsBackToOpaquePlateWithHairline() {
        let fallback = MorphMacHeaderFade.resolve(headerHeight: 40, opaqueFallback: true)
        XCTAssertTrue(fallback.isVisible)
        XCTAssertTrue(fallback.isOpaqueFallback)
        XCTAssertTrue(fallback.showsBottomHairline)
        XCTAssertEqual(fallback.totalHeight, 40, accuracy: 0.0001)
        XCTAssertEqual(fallback.stops.map(\.opacity), [1.0, 1.0])
        XCTAssertEqual(fallback.opacity(atY: 20), 1.0, accuracy: 0.0001)
        XCTAssertEqual(fallback.opacity(atY: 40), 1.0, accuracy: 0.0001)
    }

    func testMacHeaderFadeHandlesZeroAndNegativeFeather() {
        let zero = MorphMacHeaderFade.resolve(headerHeight: 40, featherBelowHeader: 0)
        let negative = MorphMacHeaderFade.resolve(headerHeight: 40, featherBelowHeader: -8)
        XCTAssertEqual(zero, negative)
        XCTAssertEqual(zero.totalHeight, 40, accuracy: 0.0001)
        XCTAssertEqual(zero.stops.first, MorphMacHeaderFade.Stop(opacity: 0.94, location: 0.0))
        XCTAssertEqual(zero.stops.last, MorphMacHeaderFade.Stop(opacity: 0.0, location: 1.0))
        for (prev, next) in zip(zero.stops, zero.stops.dropFirst()) {
            XCTAssertGreaterThan(next.location, prev.location)
            XCTAssertLessThan(next.opacity, prev.opacity)
        }
    }
}
