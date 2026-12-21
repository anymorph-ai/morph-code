import Foundation

/// Text selection highlight specification across light and dark appearances.
///
/// Light mode honors the user's macOS system highlight color first, and only falls back to an Antigravity-editor-inspired
/// ice-blue wash (`#B4D5FE` @ 40%, compositing to `#E1EEFF` on pure white) when macOS's default Multicolor accent causes
/// AppKit to derive an achromatic gray from Morph's monochrome `AccentColor` (or when a system color would leave `#161616`
/// ink below WCAG AA contrast on white). Dark mode leaves platform selection fills untouched.
public struct MorphTextSelectionStyle: Equatable, Sendable {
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

        /// WCAG 2.1 contrast ratio between `foregroundHex` and this translucent highlight laid over `backgroundHex`.
        public func contrastRatio(foregroundHex: UInt32, overBackgroundHex backgroundHex: UInt32) -> Double {
            let bg = compositedOver(backgroundHex: backgroundHex)
            return Self.contrastRatio(foregroundHex: foregroundHex, overRGB: bg)
        }

        fileprivate static func contrastRatio(
            foregroundHex: UInt32,
            overRGB bg: (r: Double, g: Double, b: Double)
        ) -> Double {
            let bgLum = relativeLuminance(r: bg.r, g: bg.g, b: bg.b)
            let fgLum = relativeLuminance(
                r: Double((foregroundHex >> 16) & 0xFF),
                g: Double((foregroundHex >> 8) & 0xFF),
                b: Double(foregroundHex & 0xFF)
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

    /// Resolved sRGB components (each in `0...1`) of a platform-provided selection highlight color.
    public struct SystemColorComponents: Equatable, Sendable {
        public let red: Double
        public let green: Double
        public let blue: Double
        public let alpha: Double

        public init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
            self.red = min(1.0, max(0.0, red))
            self.green = min(1.0, max(0.0, green))
            self.blue = min(1.0, max(0.0, blue))
            self.alpha = min(1.0, max(0.0, alpha))
        }

        /// Spread across RGB channels (`0...1`); near zero for neutral gray derived from a monochrome accent.
        public var chroma: Double {
            max(red, max(green, blue)) - min(red, min(green, blue))
        }

        public func compositedOver(backgroundHex: UInt32) -> (r: Double, g: Double, b: Double) {
            let br = Double((backgroundHex >> 16) & 0xFF)
            let bg = Double((backgroundHex >> 8) & 0xFF)
            let bb = Double(backgroundHex & 0xFF)
            return (
                r: (red * 255.0) * alpha + br * (1.0 - alpha),
                g: (green * 255.0) * alpha + bg * (1.0 - alpha),
                b: (blue * 255.0) * alpha + bb * (1.0 - alpha)
            )
        }

        public func contrastRatio(foregroundHex: UInt32, overBackgroundHex backgroundHex: UInt32) -> Double {
            ColorSpec.contrastRatio(foregroundHex: foregroundHex, overRGB: compositedOver(backgroundHex: backgroundHex))
        }
    }

    /// Fallback highlight fill when a light-mode platform color collapses to monochrome-accent gray; `nil` preserves
    /// the platform default unconditionally.
    public let textBackground: ColorSpec?
    /// Highlight fill for the interactive terminal view when no platform light selection highlight is active.
    public let terminalBackground: ColorSpec

    public init(textBackground: ColorSpec?, terminalBackground: ColorSpec) {
        self.textBackground = textBackground
        self.terminalBackground = terminalBackground
    }

    /// Antigravity editor light-mode selection wash (`rgba(180, 213, 254, 0.40)`).
    public static let lightHighlight = ColorSpec(hex: 0xB4D5FE, alpha: 0.40)

    /// Minimum sRGB channel spread considered a chromatic user-chosen highlight rather than monochrome gray.
    public static let achromaticChromaThreshold = 0.04
    /// Minimum WCAG AA contrast required for `#161616` body ink over a light-mode selection wash on `#FFFFFF`.
    public static let minimumLightBodyContrast = 4.5

    public static let light = MorphTextSelectionStyle(
        textBackground: lightHighlight,
        terminalBackground: lightHighlight
    )

    public static let dark = MorphTextSelectionStyle(
        textBackground: nil,
        terminalBackground: ColorSpec(hex: 0xA4A4A4, alpha: 0.32)
    )

    public static func resolved(isDark: Bool) -> MorphTextSelectionStyle {
        isDark ? .dark : .light
    }

    /// Decides whether light mode should substitute `lightHighlight` instead of the resolved macOS system selection
    /// background color.
    ///
    /// - Parameters:
    ///   - systemColor: sRGB components of AppKit's unswizzled `NSColor.selectedTextBackgroundColor` in light aqua.
    ///   - hasExplicitUserAccent: `true` when `AppleAccentColor` is set in macOS defaults (i.e. not default Multicolor).
    ///   - hasExplicitUserHighlight: `true` when `AppleHighlightColor` is explicitly set in macOS defaults.
    public static func shouldUseLightFallback(
        systemColor: SystemColorComponents,
        hasExplicitUserAccent: Bool,
        hasExplicitUserHighlight: Bool
    ) -> Bool {
        let contrastOnWhite = systemColor.contrastRatio(foregroundHex: 0x161616, overBackgroundHex: 0xFFFFFF)
        if contrastOnWhite < minimumLightBodyContrast {
            return true
        }
        if hasExplicitUserAccent || hasExplicitUserHighlight {
            return false
        }
        return systemColor.chroma < achromaticChromaThreshold
    }
}
