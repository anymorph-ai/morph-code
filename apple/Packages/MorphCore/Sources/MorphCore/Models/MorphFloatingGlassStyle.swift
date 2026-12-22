import Foundation

/// Pure style and backing rules for floating Liquid Glass chrome across macOS and iOS.
///
/// Native Liquid Glass is reserved for floating controls, capsules, popovers, and media overlays that sit above
/// content; inline content cards, message bubbles, composers, and modal dialogs stay opaque.
public struct MorphFloatingGlassStyle: Equatable, Sendable {
    public enum Variant: Equatable, Hashable, Sendable {
        /// Circular or compact floating control button (e.g. jump-to-latest, iPhone header discs).
        case control
        /// Floating capsule bar or HUD (e.g. selection quote bar, hover toolbar, notice toast, find bar).
        case capsule
        /// Floating dropdown panel or autocomplete popover over content.
        case popover
        /// Controls laid over photography or artwork (e.g. image lightbox actions).
        case mediaControl
    }

    public enum Backing: Equatable, Hashable, Sendable {
        /// Native macOS 26+ / iOS 26+ Liquid Glass (`NSGlassEffectView` / `.glassEffect`).
        case nativeLiquidGlass
        /// Translucent vibrancy/material fallback on macOS 15 / iOS 18.
        case vibrancyMaterial
        /// High-contrast opaque surface when Reduce Transparency is enabled.
        case opaqueFallback
    }

    public struct ColorSpec: Equatable, Sendable {
        public let hex: UInt32
        public let alpha: Double

        public init(hex: UInt32, alpha: Double = 1.0) {
            self.hex = hex
            self.alpha = alpha
        }
    }

    /// Light-mode perimeter softening rules for native Liquid Glass surfaces.
    ///
    /// Replaces macOS 26+'s dark refractive edge rim (`.glassEffect` exterior fringe, `NSGlassEffectView` corner
    /// bevels, and `NSPanel.hasShadow`'s heavy gray outline) with a delicate Overview-matched hairline and soft
    /// ambient shadow while preserving real behind-surface frosted refraction.
    public struct NativeEdgeSoftening: Equatable, Sendable {
        public let edgeVeil: ColorSpec
        public let edgeVeilLineWidth: Double
        public let stroke: ColorSpec
        public let strokeLineWidth: Double
        public let shadowOpacity: Double
        public let panelShadowInset: Double

        public init(
            edgeVeil: ColorSpec,
            edgeVeilLineWidth: Double,
            stroke: ColorSpec,
            strokeLineWidth: Double,
            shadowOpacity: Double,
            panelShadowInset: Double
        ) {
            self.edgeVeil = edgeVeil
            self.edgeVeilLineWidth = edgeVeilLineWidth
            self.stroke = stroke
            self.strokeLineWidth = strokeLineWidth
            self.shadowOpacity = shadowOpacity
            self.panelShadowInset = panelShadowInset
        }
    }

    public let pillHoverFill: ColorSpec
    public let pillPressedFill: ColorSpec
    public let rowHighlightFill: ColorSpec
    public let hairlineDivider: ColorSpec
    /// Appearance-matched tint applied behind AppKit `NSGlassEffectView` in floating panels so light-mode panels stay
    /// bright even when overhanging dark windows or wallpapers.
    public let nativePanelTint: ColorSpec
    /// Translucent high-key wash layered inside native Liquid Glass content so light-mode floating surfaces stay
    /// luminous white glass matching the Overview panel and sidebar instead of macOS's dull gray default backing.
    public let nativeSurfaceWash: ColorSpec?
    /// Perimeter veil, hairline stroke, and soft shadow that align light-mode native Liquid Glass borders with the
    /// Overview panel (`nil` in dark mode so native dark glass specular rims remain intact).
    public let nativeEdgeSoftening: NativeEdgeSoftening?
    public let fallbackTint: ColorSpec
    public let fallbackStroke: ColorSpec
    public let reducedTransparencySurface: ColorSpec
    public let reducedTransparencyStroke: ColorSpec
    public let mediaFallbackFill: ColorSpec
    public let mediaFallbackStroke: ColorSpec
    public let popoverCornerRadius: Double
    public let fallbackShadowOpacity: Double

    public init(
        pillHoverFill: ColorSpec,
        pillPressedFill: ColorSpec,
        rowHighlightFill: ColorSpec,
        hairlineDivider: ColorSpec,
        nativePanelTint: ColorSpec,
        nativeSurfaceWash: ColorSpec? = nil,
        nativeEdgeSoftening: NativeEdgeSoftening? = nil,
        fallbackTint: ColorSpec,
        fallbackStroke: ColorSpec,
        reducedTransparencySurface: ColorSpec,
        reducedTransparencyStroke: ColorSpec,
        mediaFallbackFill: ColorSpec,
        mediaFallbackStroke: ColorSpec,
        popoverCornerRadius: Double,
        fallbackShadowOpacity: Double
    ) {
        self.pillHoverFill = pillHoverFill
        self.pillPressedFill = pillPressedFill
        self.rowHighlightFill = rowHighlightFill
        self.hairlineDivider = hairlineDivider
        self.nativePanelTint = nativePanelTint
        self.nativeSurfaceWash = nativeSurfaceWash
        self.nativeEdgeSoftening = nativeEdgeSoftening
        self.fallbackTint = fallbackTint
        self.fallbackStroke = fallbackStroke
        self.reducedTransparencySurface = reducedTransparencySurface
        self.reducedTransparencyStroke = reducedTransparencyStroke
        self.mediaFallbackFill = mediaFallbackFill
        self.mediaFallbackStroke = mediaFallbackStroke
        self.popoverCornerRadius = popoverCornerRadius
        self.fallbackShadowOpacity = fallbackShadowOpacity
    }

    public static let light = MorphFloatingGlassStyle(
        pillHoverFill: ColorSpec(hex: 0x161616, alpha: 0.065),
        pillPressedFill: ColorSpec(hex: 0x161616, alpha: 0.115),
        rowHighlightFill: ColorSpec(hex: 0x161616, alpha: 0.065),
        hairlineDivider: ColorSpec(hex: 0x161616, alpha: 0.11),
        nativePanelTint: ColorSpec(hex: 0xFFFFFF, alpha: 0.80),
        nativeSurfaceWash: ColorSpec(hex: 0xFFFFFF, alpha: 0.76),
        nativeEdgeSoftening: NativeEdgeSoftening(
            edgeVeil: ColorSpec(hex: 0xFFFFFF, alpha: 0.88),
            edgeVeilLineWidth: 1.5,
            stroke: ColorSpec(hex: 0xA4A4A4, alpha: 0.12),
            strokeLineWidth: 1.0,
            shadowOpacity: 0.065,
            panelShadowInset: 28
        ),
        fallbackTint: ColorSpec(hex: 0xFFFFFF, alpha: 0.84),
        fallbackStroke: ColorSpec(hex: 0xA4A4A4, alpha: 0.14),
        reducedTransparencySurface: ColorSpec(hex: 0xFFFFFF, alpha: 1.0),
        reducedTransparencyStroke: ColorSpec(hex: 0x161616, alpha: 0.18),
        mediaFallbackFill: ColorSpec(hex: 0xFFFFFF, alpha: 0.18),
        mediaFallbackStroke: ColorSpec(hex: 0xFFFFFF, alpha: 0.24),
        popoverCornerRadius: 14,
        fallbackShadowOpacity: 0.08
    )

    public static let dark = MorphFloatingGlassStyle(
        pillHoverFill: ColorSpec(hex: 0xFAFAFA, alpha: 0.11),
        pillPressedFill: ColorSpec(hex: 0xFAFAFA, alpha: 0.18),
        rowHighlightFill: ColorSpec(hex: 0xFAFAFA, alpha: 0.10),
        hairlineDivider: ColorSpec(hex: 0xFAFAFA, alpha: 0.14),
        nativePanelTint: ColorSpec(hex: 0x0C0C0E, alpha: 0.68),
        nativeSurfaceWash: nil,
        nativeEdgeSoftening: nil,
        fallbackTint: ColorSpec(hex: 0x1C1C1E, alpha: 0.74),
        fallbackStroke: ColorSpec(hex: 0xFAFAFA, alpha: 0.14),
        reducedTransparencySurface: ColorSpec(hex: 0x161616, alpha: 1.0),
        reducedTransparencyStroke: ColorSpec(hex: 0xFAFAFA, alpha: 0.16),
        mediaFallbackFill: ColorSpec(hex: 0xFFFFFF, alpha: 0.18),
        mediaFallbackStroke: ColorSpec(hex: 0xFFFFFF, alpha: 0.24),
        popoverCornerRadius: 14,
        fallbackShadowOpacity: 0.42
    )

    public static func resolved(isDark: Bool) -> MorphFloatingGlassStyle {
        isDark ? .dark : .light
    }

    public func nativeSurfaceWash(for variant: Variant) -> ColorSpec? {
        guard !Self.usesClearGlass(for: variant) else { return nil }
        return nativeSurfaceWash
    }

    public func nativeEdgeSoftening(for variant: Variant) -> NativeEdgeSoftening? {
        guard !Self.usesClearGlass(for: variant) else { return nil }
        return nativeEdgeSoftening
    }

    /// Transparent padding reserved around standalone `NSPanel` floating cards when drawing a soft custom shadow
    /// instead of WindowServer's `hasShadow = true` outline (`0` when native window shadow is kept).
    public func panelShadowInset(for backing: Backing) -> Double {
        guard backing != .opaqueFallback, let softening = nativeEdgeSoftening else {
            return 0
        }
        return softening.panelShadowInset
    }

    public static func resolveBacking(supportsNativeLiquidGlass: Bool, reduceTransparency: Bool) -> Backing {
        if reduceTransparency {
            return .opaqueFallback
        }
        return supportsNativeLiquidGlass ? .nativeLiquidGlass : .vibrancyMaterial
    }

    public static func usesInteractiveGlass(for variant: Variant) -> Bool {
        switch variant {
        case .control, .mediaControl:
            return true
        case .capsule, .popover:
            return false
        }
    }

    public static func usesClearGlass(for variant: Variant) -> Bool {
        variant == .mediaControl
    }
}

/// Geometry and Option-A presentation spec for the macOS floating Quote / Side Chat selection capsule.
public struct MorphQuoteBarStyle: Equatable, Sendable {
    public let height: Double
    public let outerInset: Double
    public let segmentGap: Double
    public let segmentHorizontalPadding: Double
    public let iconPointSize: Double
    public let iconLabelSpacing: Double
    public let fontSize: Double
    public let dividerWidth: Double
    public let dividerHeight: Double
    public let showsInlineShortcuts: Bool
    public let appearDuration: Double

    public var cornerRadius: Double { height / 2.0 }
    public var innerPillCornerRadius: Double { max(0, (height - outerInset * 2.0) / 2.0) }

    public init(
        height: Double,
        outerInset: Double,
        segmentGap: Double,
        segmentHorizontalPadding: Double,
        iconPointSize: Double,
        iconLabelSpacing: Double,
        fontSize: Double,
        dividerWidth: Double,
        dividerHeight: Double,
        showsInlineShortcuts: Bool,
        appearDuration: Double
    ) {
        self.height = height
        self.outerInset = outerInset
        self.segmentGap = segmentGap
        self.segmentHorizontalPadding = segmentHorizontalPadding
        self.iconPointSize = iconPointSize
        self.iconLabelSpacing = iconLabelSpacing
        self.fontSize = fontSize
        self.dividerWidth = dividerWidth
        self.dividerHeight = dividerHeight
        self.showsInlineShortcuts = showsInlineShortcuts
        self.appearDuration = appearDuration
    }

    public static let standard = MorphQuoteBarStyle(
        height: 30,
        outerInset: 3,
        segmentGap: 2,
        segmentHorizontalPadding: 10,
        iconPointSize: 11,
        iconLabelSpacing: 5,
        fontSize: 12,
        dividerWidth: 1,
        dividerHeight: 13,
        showsInlineShortcuts: false,
        appearDuration: 0.12
    )

    public func appearAnimationDuration(reduceMotion: Bool) -> Double {
        reduceMotion ? 0 : appearDuration
    }

    public static func symbolName(for segment: CodeQuoteBarSegment) -> String {
        switch segment {
        case .quote: return "quote.opening"
        case .sideChat: return "bubble.left.and.bubble.right"
        }
    }

    public static func shortcutHint(for segment: CodeQuoteBarSegment) -> String {
        switch segment {
        case .quote: return "⌘L"
        case .sideChat: return "⇧⌘L"
        }
    }

    public static func tooltipText(label: String, for segment: CodeQuoteBarSegment) -> String {
        "\(label)  \(shortcutHint(for: segment))"
    }
}

/// Geometry and opacity stop rules for the iPhone floating-header top status-bar protection fade.
///
/// The floating Liquid Glass header controls (back button, title capsule, overflow menu) sit directly over scrolling
/// content with no opaque bar plate behind them; only the status-bar region receives a single translucent top fade
/// from `y = 0` so system status indicators stay legible without a 100% opaque plateau while content refracts cleanly
/// through the glass controls below. Falls back to an opaque status-bar strip under Reduce Transparency.
public struct MorphPhoneStatusBarFade: Equatable, Sendable {
    public struct Stop: Equatable, Sendable {
        public let opacity: Double
        public let location: Double

        public init(opacity: Double, location: Double) {
            self.opacity = opacity
            self.location = location
        }
    }

    public let totalHeight: Double
    public let stops: [Stop]
    public let isOpaqueFallback: Bool

    public var isVisible: Bool { totalHeight > 0 }

    /// Short feather past the raw top safe area so the single translucent fade finishes softly along the top rim of
    /// the 40 pt floating controls (`topPadding = 2 pt`) without veiling their body or the conversation below.
    public static let defaultFeatherBelowSafeArea: Double = 6

    public init(totalHeight: Double, stops: [Stop], isOpaqueFallback: Bool = false) {
        self.totalHeight = totalHeight
        self.stops = stops
        self.isOpaqueFallback = isOpaqueFallback
    }

    public static let hidden = MorphPhoneStatusBarFade(totalHeight: 0, stops: [], isOpaqueFallback: false)

    public static func resolve(
        rawTopSafeArea: Double,
        hasVerticalBar: Bool,
        featherBelowSafeArea: Double = defaultFeatherBelowSafeArea,
        opaqueFallback: Bool = false
    ) -> MorphPhoneStatusBarFade {
        guard !hasVerticalBar, rawTopSafeArea > 0 else {
            return .hidden
        }
        if opaqueFallback {
            return MorphPhoneStatusBarFade(
                totalHeight: rawTopSafeArea,
                stops: [
                    Stop(opacity: 1.0, location: 0.0),
                    Stop(opacity: 1.0, location: 1.0),
                ],
                isOpaqueFallback: true
            )
        }
        let feather = max(0, featherBelowSafeArea)
        let totalHeight = rawTopSafeArea + feather
        let upperStatus = min(1.0, max(0.0, (rawTopSafeArea * 0.45) / totalHeight))
        let lowerStatus = min(1.0, max(upperStatus, (rawTopSafeArea * 0.72) / totalHeight))
        if feather == 0 {
            return MorphPhoneStatusBarFade(
                totalHeight: totalHeight,
                stops: [
                    Stop(opacity: 0.92, location: 0.0),
                    Stop(opacity: 0.84, location: upperStatus),
                    Stop(opacity: 0.52, location: lowerStatus),
                    Stop(opacity: 0.0, location: 1.0),
                ],
                isOpaqueFallback: false
            )
        }
        let safeAreaBottom = min(1.0, max(lowerStatus, rawTopSafeArea / totalHeight))
        return MorphPhoneStatusBarFade(
            totalHeight: totalHeight,
            stops: [
                Stop(opacity: 0.92, location: 0.0),
                Stop(opacity: 0.84, location: upperStatus),
                Stop(opacity: 0.54, location: lowerStatus),
                Stop(opacity: 0.16, location: safeAreaBottom),
                Stop(opacity: 0.0, location: 1.0),
            ],
            isOpaqueFallback: false
        )
    }

    /// Evaluates the interpolated veil opacity at vertical offset `y` (in points from the top edge).
    public func opacity(atY y: Double) -> Double {
        guard isVisible, let first = stops.first, let last = stops.last else {
            return 0
        }
        if y <= 0 { return first.opacity }
        if y >= totalHeight { return last.opacity }
        let target = y / totalHeight
        for (prev, next) in zip(stops, stops.dropFirst()) {
            if target <= next.location {
                let span = next.location - prev.location
                guard span > 0 else { return next.opacity }
                let t = (target - prev.location) / span
                return prev.opacity + (next.opacity - prev.opacity) * t
            }
        }
        return last.opacity
    }
}

/// Geometry and opacity stop rules for macOS floating main-window and secondary-thread header fades.
///
/// Scrolling conversations and documents pass behind the custom 40 pt header bar and dissolve softly toward the top
/// edge without a hard 1 px divider, preserving title/button contrast while avoiding abrupt text clipping. Falls back
/// to an opaque header plate with a 1 px hairline under Reduce Transparency or when a solid strip attaches directly
/// below the header.
public struct MorphMacHeaderFade: Equatable, Sendable {
    public struct Stop: Equatable, Sendable {
        public let opacity: Double
        public let location: Double

        public init(opacity: Double, location: Double) {
            self.opacity = opacity
            self.location = location
        }
    }

    public let totalHeight: Double
    public let stops: [Stop]
    public let showsBottomHairline: Bool
    public let isOpaqueFallback: Bool

    public var isVisible: Bool { totalHeight > 0 }

    /// Short feather below the 40 pt header so the single translucent fade finishes cleanly by 50 pt, right before
    /// resting content and floating banners begin.
    public static let defaultFeatherBelowHeader: Double = 10

    public init(
        totalHeight: Double,
        stops: [Stop],
        showsBottomHairline: Bool,
        isOpaqueFallback: Bool
    ) {
        self.totalHeight = totalHeight
        self.stops = stops
        self.showsBottomHairline = showsBottomHairline
        self.isOpaqueFallback = isOpaqueFallback
    }

    public static let hidden = MorphMacHeaderFade(
        totalHeight: 0,
        stops: [],
        showsBottomHairline: false,
        isOpaqueFallback: false
    )

    public static func resolve(
        headerHeight: Double = MacTrafficLightLayout.defaultHeaderHeight,
        featherBelowHeader: Double = defaultFeatherBelowHeader,
        opaqueFallback: Bool = false
    ) -> MorphMacHeaderFade {
        guard headerHeight > 0 else {
            return .hidden
        }
        if opaqueFallback {
            return MorphMacHeaderFade(
                totalHeight: headerHeight,
                stops: [
                    Stop(opacity: 1.0, location: 0.0),
                    Stop(opacity: 1.0, location: 1.0),
                ],
                showsBottomHairline: true,
                isOpaqueFallback: true
            )
        }
        let feather = max(0, featherBelowHeader)
        let totalHeight = headerHeight + feather
        let upperHeader = min(1.0, max(0.0, (headerHeight * 0.40) / totalHeight))
        let lowerHeader = min(1.0, max(upperHeader, (headerHeight * 0.65) / totalHeight))
        let headerTail = min(1.0, max(lowerHeader, (headerHeight * 0.85) / totalHeight))
        if feather == 0 {
            return MorphMacHeaderFade(
                totalHeight: totalHeight,
                stops: [
                    Stop(opacity: 0.94, location: 0.0),
                    Stop(opacity: 0.90, location: upperHeader),
                    Stop(opacity: 0.72, location: lowerHeader),
                    Stop(opacity: 0.34, location: headerTail),
                    Stop(opacity: 0.0, location: 1.0),
                ],
                showsBottomHairline: false,
                isOpaqueFallback: false
            )
        }
        let headerBottom = min(1.0, max(headerTail, headerHeight / totalHeight))
        let tailMid = min(1.0, max(headerBottom, (headerHeight + feather * 0.50) / totalHeight))
        return MorphMacHeaderFade(
            totalHeight: totalHeight,
            stops: [
                Stop(opacity: 0.94, location: 0.0),
                Stop(opacity: 0.90, location: upperHeader),
                Stop(opacity: 0.78, location: lowerHeader),
                Stop(opacity: 0.56, location: headerTail),
                Stop(opacity: 0.30, location: headerBottom),
                Stop(opacity: 0.10, location: tailMid),
                Stop(opacity: 0.0, location: 1.0),
            ],
            showsBottomHairline: false,
            isOpaqueFallback: false
        )
    }

    /// Evaluates the interpolated veil opacity at vertical offset `y` (in points from the top edge).
    public func opacity(atY y: Double) -> Double {
        guard isVisible, let first = stops.first, let last = stops.last else {
            return 0
        }
        if y <= 0 { return first.opacity }
        if y >= totalHeight { return last.opacity }
        let target = y / totalHeight
        for (prev, next) in zip(stops, stops.dropFirst()) {
            if target <= next.location {
                let span = next.location - prev.location
                guard span > 0 else { return next.opacity }
                let fraction = (target - prev.location) / span
                return prev.opacity + (next.opacity - prev.opacity) * fraction
            }
        }
        return last.opacity
    }
}

/// Pure text formatting helpers for native macOS/iOS system `Menu` rows, section headers, and trailing badges.
public enum MorphNativeMenuFormatting {
    /// Trims to the first non-empty line and clips with an ellipsis so system menus never stretch horizontally.
    public static func singleLine(_ text: String, limit: Int = 72) -> String {
        let trimmed = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard limit > 1, trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit - 1)) + "…"
    }

    /// Combines a section header title with an optional status suffix (e.g. `"Claude · Weekly quota reached"`).
    public static func sectionTitle(_ title: String, status: String?) -> String {
        let cleanTitle = singleLine(title, limit: 64)
        guard let status else { return cleanTitle }
        let cleanStatus = singleLine(status, limit: 48)
        guard !cleanStatus.isEmpty else { return cleanTitle }
        return "\(cleanTitle) · \(cleanStatus)"
    }

    /// Combines optional tag and trailing text for a macOS native menu `.badge` while avoiding duplicates.
    public static func badgeText(tag: String?, trailing: String?) -> String? {
        let parts = [tag, trailing]
            .compactMap { value -> String? in
                guard let value else { return nil }
                let clean = singleLine(value, limit: 36)
                return clean.isEmpty ? nil : clean
            }
        guard !parts.isEmpty else { return nil }
        var deduped: [String] = []
        for part in parts where !deduped.contains(part) {
            deduped.append(part)
        }
        return deduped.joined(separator: " · ")
    }

    /// Combines optional tag, trailing hint, and subtitle for iOS `UIMenu` rows (where trailing badges are not drawn).
    public static func iosSubtitle(subtitle: String?, tag: String?, trailing: String?) -> String? {
        var parts: [String] = []
        if let badge = badgeText(tag: tag, trailing: trailing) {
            parts.append(badge)
        }
        if let subtitle {
            let clean = singleLine(subtitle, limit: 72)
            if !clean.isEmpty {
                parts.append(clean)
            }
        }
        guard !parts.isEmpty else { return nil }
        return singleLine(parts.joined(separator: " · "), limit: 84)
    }
}
