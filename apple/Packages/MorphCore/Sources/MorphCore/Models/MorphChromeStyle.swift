import Foundation

/// Chrome ink, effort gauge, and primary tab styling across light and dark appearances.
///
/// Light mode keeps pure `#161616` (`fgPrimary`) reserved for titles, bold text, and primary actions while softening
/// surrounding UI chrome (composer controls, toolbar icons, effort dial strokes, and the selected primary tab) so
/// pure-white surfaces never feel weighed down by heavy black ink blocks.
public struct MorphChromeStyle: Equatable, Sendable {
    public struct ColorSpec: Equatable, Sendable {
        public let hex: UInt32
        public let alpha: Double

        public init(hex: UInt32, alpha: Double = 1.0) {
            self.hex = hex
            self.alpha = alpha
        }

        /// sRGB channels (0...255) after standard source-over alpha compositing onto an opaque background hex.
        public func compositedOver(backgroundHex: UInt32) -> (r: Double, g: Double, b: Double) {
            let a = min(1.0, max(0.0, alpha))
            let sr = Double((hex >> 16) & 0xFF)
            let sg = Double((hex >> 8) & 0xFF)
            let sb = Double(hex & 0xFF)
            let br = Double((backgroundHex >> 16) & 0xFF)
            let bg = Double((backgroundHex >> 8) & 0xFF)
            let bb = Double(backgroundHex & 0xFF)
            return (
                r: sr * a + br * (1.0 - a),
                g: sg * a + bg * (1.0 - a),
                b: sb * a + bb * (1.0 - a)
            )
        }

        /// WCAG 2.1 contrast ratio between this color (composited over `backgroundHex`) and `backgroundHex`.
        public func contrastRatio(overBackgroundHex backgroundHex: UInt32) -> Double {
            let fg = compositedOver(backgroundHex: backgroundHex)
            let fgLum = Self.relativeLuminance(r: fg.r, g: fg.g, b: fg.b)
            let bgLum = Self.relativeLuminance(
                r: Double((backgroundHex >> 16) & 0xFF),
                g: Double((backgroundHex >> 8) & 0xFF),
                b: Double(backgroundHex & 0xFF)
            )
            let lighter = max(bgLum, fgLum)
            let darker = min(bgLum, fgLum)
            return (lighter + 0.05) / (darker + 0.05)
        }

        private static func relativeLuminance(r: Double, g: Double, b: Double) -> Double {
            func linearize(_ channel255: Double) -> Double {
                let c = channel255 / 255.0
                return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
        }
    }

    public struct Composer: Equatable, Sendable {
        /// Attenuation applied to solid-filled brand logos beside composer text so their optical weight matches SF Pro.
        public let brandGlyphOpacity: Double
        /// Mini effort gauge track opacity relative to the icon's tint.
        public let effortIconTrackOpacity: Double
        /// Mini effort gauge active arc opacity relative to the icon's tint.
        public let effortIconActiveArcOpacity: Double
        public let effortIconTrackLineWidth: Double
        public let effortIconActiveArcLineWidth: Double
        public let effortIconNeedleLineWidth: Double
        public let effortIconHubDiameter: Double
        /// Stroke width for the compact composer context-window progress ring (12-14pt).
        public let contextRingLineWidth: Double
        /// Horizontal inset for the composer's bottom action and dictation bars inside the rounded card.
        public let actionBarHorizontalPadding: Double

        public init(
            brandGlyphOpacity: Double,
            effortIconTrackOpacity: Double,
            effortIconActiveArcOpacity: Double,
            effortIconTrackLineWidth: Double,
            effortIconActiveArcLineWidth: Double,
            effortIconNeedleLineWidth: Double,
            effortIconHubDiameter: Double,
            contextRingLineWidth: Double,
            actionBarHorizontalPadding: Double = 12
        ) {
            self.brandGlyphOpacity = brandGlyphOpacity
            self.effortIconTrackOpacity = effortIconTrackOpacity
            self.effortIconActiveArcOpacity = effortIconActiveArcOpacity
            self.effortIconTrackLineWidth = effortIconTrackLineWidth
            self.effortIconActiveArcLineWidth = effortIconActiveArcLineWidth
            self.effortIconNeedleLineWidth = effortIconNeedleLineWidth
            self.effortIconHubDiameter = effortIconHubDiameter
            self.contextRingLineWidth = contextRingLineWidth
            self.actionBarHorizontalPadding = actionBarHorizontalPadding
        }
    }

    public struct EffortDial: Equatable, Sendable {
        public let arcLineWidth: Double
        public let trackOpacity: Double
        public let activeArcMinOpacity: Double
        public let activeArcMaxOpacity: Double
        public let needleOpacity: Double
        public let hubDiameter: Double
        public let hubCenterDiameter: Double
        public let needleBaseHalfWidth: Double
        public let litDotOpacity: Double
        public let unlitDotOpacity: Double
        public let dotDiameter: Double
        public let majorTickOpacity: Double
        public let minorTickOpacity: Double
        public let majorTickLineWidth: Double
        public let minorTickLineWidth: Double

        public init(
            arcLineWidth: Double,
            trackOpacity: Double,
            activeArcMinOpacity: Double,
            activeArcMaxOpacity: Double,
            needleOpacity: Double,
            hubDiameter: Double,
            hubCenterDiameter: Double,
            needleBaseHalfWidth: Double,
            litDotOpacity: Double,
            unlitDotOpacity: Double,
            dotDiameter: Double,
            majorTickOpacity: Double,
            minorTickOpacity: Double,
            majorTickLineWidth: Double,
            minorTickLineWidth: Double
        ) {
            self.arcLineWidth = arcLineWidth
            self.trackOpacity = trackOpacity
            self.activeArcMinOpacity = activeArcMinOpacity
            self.activeArcMaxOpacity = activeArcMaxOpacity
            self.needleOpacity = needleOpacity
            self.hubDiameter = hubDiameter
            self.hubCenterDiameter = hubCenterDiameter
            self.needleBaseHalfWidth = needleBaseHalfWidth
            self.litDotOpacity = litDotOpacity
            self.unlitDotOpacity = unlitDotOpacity
            self.dotDiameter = dotDiameter
            self.majorTickOpacity = majorTickOpacity
            self.minorTickOpacity = minorTickOpacity
            self.majorTickLineWidth = majorTickLineWidth
            self.minorTickLineWidth = minorTickLineWidth
        }

        /// Step-scaled active arc opacity from `activeArcMinOpacity` (Low) to `activeArcMaxOpacity` (Max).
        public func activeArcOpacity(progress: Double) -> Double {
            let clamped = min(1.0, max(0.0, progress))
            return activeArcMinOpacity + (activeArcMaxOpacity - activeArcMinOpacity) * clamped
        }
    }

    public struct PrimaryTab: Equatable, Sendable {
        /// Whether selected SF Symbol tabs use `.fill` (false keeps lighter outline strokes).
        public let usesFilledSymbol: Bool
        /// Selected ink for outlined icons and tab labels.
        public let selectedInk: ColorSpec
        /// Selected ink for solid-filled marks (`Staff`'s `MorphAssistantMark`) so optical weight matches outlines.
        public let selectedSolidMarkInk: ColorSpec
        /// Selected tab pill fill (matches `MorphSidebarStyle.*.selected`).
        public let plateFill: ColorSpec
        /// Optional hairline outline around the selected tab pill (unused for flat sidebar-matched plates).
        public let plateStroke: ColorSpec?
        /// Drop shadow opacity under the selected tab pill (0.0 for flat sidebar-matched plates).
        public let plateShadowOpacity: Double

        public init(
            usesFilledSymbol: Bool,
            selectedInk: ColorSpec,
            selectedSolidMarkInk: ColorSpec,
            plateFill: ColorSpec,
            plateStroke: ColorSpec?,
            plateShadowOpacity: Double
        ) {
            self.usesFilledSymbol = usesFilledSymbol
            self.selectedInk = selectedInk
            self.selectedSolidMarkInk = selectedSolidMarkInk
            self.plateFill = plateFill
            self.plateStroke = plateStroke
            self.plateShadowOpacity = plateShadowOpacity
        }
    }

    public struct LucideIcon: Equatable, Sendable {
        /// Canonical 24×24 Lucide viewBox stroke width calibrated to match SF Symbols `.regular`.
        public let strokeWidth: Double
        /// Optical floor in points so 11-13pt icons stay crisp on 2× displays without thinning away.
        public let minLineWidth: Double
        /// Interior fill opacity for closed project folders with threads (`closedWithThreads`).
        public let closedFolderFillOpacity: Double

        public init(
            strokeWidth: Double,
            minLineWidth: Double,
            closedFolderFillOpacity: Double
        ) {
            self.strokeWidth = strokeWidth
            self.minLineWidth = minLineWidth
            self.closedFolderFillOpacity = closedFolderFillOpacity
        }

        /// Scales a 24×24 viewBox stroke width into points for `iconSize`, clamped at `minLineWidth`.
        public func resolvedLineWidth(forSize iconSize: Double, strokeWidthOverride: Double? = nil) -> Double {
            let clampedSize = max(0.0, iconSize)
            let canonical = strokeWidthOverride ?? strokeWidth
            return max(minLineWidth, canonical * (clampedSize / 24.0))
        }
    }

    public let composer: Composer
    public let effortDial: EffortDial
    public let primaryTab: PrimaryTab
    public let lucideIcon: LucideIcon

    public init(composer: Composer, effortDial: EffortDial, primaryTab: PrimaryTab, lucideIcon: LucideIcon) {
        self.composer = composer
        self.effortDial = effortDial
        self.primaryTab = primaryTab
        self.lucideIcon = lucideIcon
    }

    public static let light = MorphChromeStyle(
        composer: Composer(
            brandGlyphOpacity: 0.85,
            effortIconTrackOpacity: 0.20,
            effortIconActiveArcOpacity: 1.0,
            effortIconTrackLineWidth: 1.5,
            effortIconActiveArcLineWidth: 1.65,
            effortIconNeedleLineWidth: 1.35,
            effortIconHubDiameter: 2.5,
            contextRingLineWidth: 1.5
        ),
        effortDial: EffortDial(
            arcLineWidth: 5.75,
            trackOpacity: 0.09,
            activeArcMinOpacity: 0.36,
            activeArcMaxOpacity: 0.74,
            needleOpacity: 0.84,
            hubDiameter: 8.5,
            hubCenterDiameter: 3.5,
            needleBaseHalfWidth: 2.0,
            litDotOpacity: 0.48,
            unlitDotOpacity: 0.15,
            dotDiameter: 3.8,
            majorTickOpacity: 0.34,
            minorTickOpacity: 0.12,
            majorTickLineWidth: 1.4,
            minorTickLineWidth: 0.9
        ),
        primaryTab: PrimaryTab(
            usesFilledSymbol: false,
            selectedInk: ColorSpec(hex: 0x161616, alpha: 0.82),
            selectedSolidMarkInk: ColorSpec(hex: 0x161616, alpha: 0.78),
            plateFill: ColorSpec(
                hex: MorphSidebarStyle.light.selected.hex,
                alpha: MorphSidebarStyle.light.selected.alpha
            ),
            plateStroke: nil,
            plateShadowOpacity: 0.0
        ),
        lucideIcon: LucideIcon(
            strokeWidth: 1.80,
            minLineWidth: 1.0,
            closedFolderFillOpacity: 0.16
        )
    )

    public static let dark = MorphChromeStyle(
        composer: Composer(
            brandGlyphOpacity: 0.90,
            effortIconTrackOpacity: 0.20,
            effortIconActiveArcOpacity: 1.0,
            effortIconTrackLineWidth: 1.5,
            effortIconActiveArcLineWidth: 1.65,
            effortIconNeedleLineWidth: 1.35,
            effortIconHubDiameter: 2.5,
            contextRingLineWidth: 1.4
        ),
        effortDial: EffortDial(
            arcLineWidth: 5.75,
            trackOpacity: 0.14,
            activeArcMinOpacity: 0.48,
            activeArcMaxOpacity: 0.86,
            needleOpacity: 0.92,
            hubDiameter: 8.5,
            hubCenterDiameter: 3.5,
            needleBaseHalfWidth: 2.0,
            litDotOpacity: 0.62,
            unlitDotOpacity: 0.20,
            dotDiameter: 3.8,
            majorTickOpacity: 0.45,
            minorTickOpacity: 0.18,
            majorTickLineWidth: 1.4,
            minorTickLineWidth: 0.9
        ),
        primaryTab: PrimaryTab(
            usesFilledSymbol: false,
            selectedInk: ColorSpec(hex: 0xFAFAFA, alpha: 1.0),
            selectedSolidMarkInk: ColorSpec(hex: 0xFAFAFA, alpha: 1.0),
            plateFill: ColorSpec(
                hex: MorphSidebarStyle.dark.selected.hex,
                alpha: MorphSidebarStyle.dark.selected.alpha
            ),
            plateStroke: nil,
            plateShadowOpacity: 0.0
        ),
        lucideIcon: LucideIcon(
            strokeWidth: 1.68,
            minLineWidth: 0.95,
            closedFolderFillOpacity: 0.20
        )
    )

    /// Backing mode for `bgSurface` (`#A4A4A4 @ 10%`) containers depending on whether underlying content can show through.
    public enum SurfaceBacking: Equatable, Hashable, Sendable {
        /// Plain translucent `bgSurface` laid over an opaque canvas or card.
        case translucentSurface
        /// Frosted material blur + theme canvas veil + `bgSurface` when overlapping scrolling or live content.
        case blurredSurface
        /// Opaque `bgBase` + `bgSurface` composite when overlapping content with Reduce Transparency enabled.
        case opaqueSurface
    }

    /// Canvas veil opacity layered over `.ultraThinMaterial` before `bgSurface`.
    /// Light mode uses a stronger white veil (70%) so blurred dark text behind the shelf never reads muddy,
    /// while dark mode keeps a lighter black veil (45%) grounded on `#000000`.
    public static func surfaceBlurCanvasVeilOpacity(isDark: Bool) -> Double {
        isDark ? 0.45 : 0.70
    }

    public static func resolveSurfaceBacking(
        overlapsContent: Bool,
        reduceTransparency: Bool
    ) -> SurfaceBacking {
        guard overlapsContent else { return .translucentSurface }
        return reduceTransparency ? .opaqueSurface : .blurredSurface
    }

    public static func resolved(isDark: Bool) -> MorphChromeStyle {
        isDark ? .dark : .light
    }
}
