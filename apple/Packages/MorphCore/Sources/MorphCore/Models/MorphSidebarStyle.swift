import Foundation

/// Color and vibrancy specification for Morph's sidebar column across light and dark appearances.
///
/// Light mode pairs macOS behind-window sidebar vibrancy with a high-key white veil (~90% effective white glass),
/// a faint 1px hairline divider (`#161616` @ 7%), and soft recessed selection/hover fills (`#161616` @ 5.5% / 3%).
/// Dark mode stays on the pure black (`#000000`) canvas with opaque gray selection steps.
public struct MorphSidebarStyle: Equatable, Sendable {
    public struct ColorSpec: Equatable, Sendable {
        public let hex: UInt32
        public let alpha: Double

        public init(hex: UInt32, alpha: Double = 1.0) {
            self.hex = hex
            self.alpha = alpha
        }
    }

    public let usesBehindWindowVibrancy: Bool
    /// White overlay opacity laid above macOS `.sidebar` vibrancy material.
    public let vibrancyWhiteTintOpacity: Double
    /// Opaque surface used when macOS Reduce Transparency is enabled.
    public let reducedTransparencyBackground: ColorSpec
    /// Opaque sidebar background for non-vibrancy columns (iPadOS, Settings navigation).
    public let opaqueBackground: ColorSpec
    public let divider: ColorSpec
    public let selected: ColorSpec
    public let hover: ColorSpec
    public let searchFill: ColorSpec

    public init(
        usesBehindWindowVibrancy: Bool,
        vibrancyWhiteTintOpacity: Double,
        reducedTransparencyBackground: ColorSpec,
        opaqueBackground: ColorSpec,
        divider: ColorSpec,
        selected: ColorSpec,
        hover: ColorSpec,
        searchFill: ColorSpec
    ) {
        self.usesBehindWindowVibrancy = usesBehindWindowVibrancy
        self.vibrancyWhiteTintOpacity = vibrancyWhiteTintOpacity
        self.reducedTransparencyBackground = reducedTransparencyBackground
        self.opaqueBackground = opaqueBackground
        self.divider = divider
        self.selected = selected
        self.hover = hover
        self.searchFill = searchFill
    }

    /// Light mode: crisp high-key white glass over macOS `.popover` vibrancy (85% white veil balancing bright glass
    /// clarity with visible behind-window desktop bleed-through), faint 1px divider (5.5%), and soft recessed
    /// selection (4.5%), hover (2.5%), and search (3.5%) fills.
    public static let light = MorphSidebarStyle(
        usesBehindWindowVibrancy: true,
        vibrancyWhiteTintOpacity: 0.85,
        reducedTransparencyBackground: ColorSpec(hex: 0xFCFCFC),
        opaqueBackground: ColorSpec(hex: 0xFCFCFC),
        divider: ColorSpec(hex: 0x161616, alpha: 0.055),
        selected: ColorSpec(hex: 0x161616, alpha: 0.045),
        hover: ColorSpec(hex: 0x161616, alpha: 0.025),
        searchFill: ColorSpec(hex: 0x161616, alpha: 0.035)
    )

    /// Dark mode: pure black canvas without vibrancy, keeping opaque gray selection steps.
    public static let dark = MorphSidebarStyle(
        usesBehindWindowVibrancy: false,
        vibrancyWhiteTintOpacity: 0.0,
        reducedTransparencyBackground: ColorSpec(hex: 0x000000),
        opaqueBackground: ColorSpec(hex: 0x000000),
        divider: ColorSpec(hex: 0xA4A4A4, alpha: 0.10),
        selected: ColorSpec(hex: 0x262626),
        hover: ColorSpec(hex: 0x1C1C1C),
        searchFill: ColorSpec(hex: 0xFAFAFA, alpha: 0.04)
    )

    public static func resolved(isDark: Bool) -> MorphSidebarStyle {
        isDark ? .dark : .light
    }

    /// Whether a macOS sidebar should render behind-window vibrancy for the current appearance and accessibility setting.
    public func shouldUseVibrancy(reduceTransparency: Bool) -> Bool {
        usesBehindWindowVibrancy && !reduceTransparency
    }

    /// Effective backdrop opacity when layering `vibrancyWhiteTintOpacity` over macOS `.sidebar` material
    /// (approximately 0.68 opaque in Aqua light appearance): `1 - (1 - m) * (1 - t)`.
    public func effectiveWhiteGlassOpacity(baseMaterialOpacity: Double = 0.68) -> Double {
        guard usesBehindWindowVibrancy else { return 1.0 }
        let clampedMaterial = min(1.0, max(0.0, baseMaterialOpacity))
        let clampedTint = min(1.0, max(0.0, vibrancyWhiteTintOpacity))
        return 1.0 - (1.0 - clampedMaterial) * (1.0 - clampedTint)
    }
}
