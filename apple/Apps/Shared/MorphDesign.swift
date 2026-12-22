import SwiftUI
import CryptoKit
import ImageIO
import WebKit
import MorphCore
#if os(macOS)
import AppKit
import ObjectiveC
import QuartzCore
#else
import UIKit
import QuartzCore
#endif

// MARK: - 1. Semantic Colors (anymorph-monorepo apps/dashboard src/styles/tokens.gen.css, :root and .dark)
//
// Dark mode draws on a black canvas, as T3 Code does: the dashboard's .dark ink, strokes and translucent fills over
// #000, and opaque gray steps for the surfaces laid on it.
//
// Morph is monochrome: ink, surfaces and strokes only. The dashboard's status, accent, brand and
// identity hues are deliberately left out; a state reads from its words, weight and icon.

public enum AnymorphColor {
    private static func dynamic(lightHex: UInt32, lightAlpha: CGFloat = 1.0, darkHex: UInt32, darkAlpha: CGFloat = 1.0) -> Color {
        #if os(macOS)
        let nsColor = NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return Self.makeNSColor(hex: isDark ? darkHex : lightHex, alpha: isDark ? darkAlpha : lightAlpha)
        }
        return Color(nsColor: nsColor)
        #else
        let uiColor = UIColor { trait in
            let isDark = trait.userInterfaceStyle == .dark
            return Self.makeUIColor(hex: isDark ? darkHex : lightHex, alpha: isDark ? darkAlpha : lightAlpha)
        }
        return Color(uiColor: uiColor)
        #endif
    }

    private static func fixed(hex: UInt32, alpha: CGFloat = 1.0) -> Color {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        return Color(.sRGB, red: r, green: g, blue: b, opacity: Double(alpha))
    }

    #if os(macOS)
    private static func makeNSColor(hex: UInt32, alpha: CGFloat) -> NSColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
    }
    #else
    private static func makeUIColor(hex: UInt32, alpha: CGFloat) -> UIColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return UIColor(red: r, green: g, blue: b, alpha: alpha)
    }
    #endif

    private static func dynamic(light: MorphSidebarStyle.ColorSpec, dark: MorphSidebarStyle.ColorSpec) -> Color {
        dynamic(lightHex: light.hex, lightAlpha: CGFloat(light.alpha), darkHex: dark.hex, darkAlpha: CGFloat(dark.alpha))
    }

    private static func dynamic(light: MorphChromeStyle.ColorSpec, dark: MorphChromeStyle.ColorSpec) -> Color {
        dynamic(lightHex: light.hex, lightAlpha: CGFloat(light.alpha), darkHex: dark.hex, darkAlpha: CGFloat(dark.alpha))
    }

    private static func dynamic(light: MorphFloatingGlassStyle.ColorSpec, dark: MorphFloatingGlassStyle.ColorSpec) -> Color {
        dynamic(lightHex: light.hex, lightAlpha: CGFloat(light.alpha), darkHex: dark.hex, darkAlpha: CGFloat(dark.alpha))
    }

    static func color(_ spec: MorphSidebarStyle.ColorSpec) -> Color {
        fixed(hex: spec.hex, alpha: CGFloat(spec.alpha))
    }

    static func color(_ spec: MorphFloatingGlassStyle.ColorSpec) -> Color {
        fixed(hex: spec.hex, alpha: CGFloat(spec.alpha))
    }

    #if os(macOS)
    static func nsColor(_ spec: MorphFloatingGlassStyle.ColorSpec) -> NSColor {
        makeNSColor(hex: spec.hex, alpha: CGFloat(spec.alpha))
    }
    #endif

    // Surfaces (background.*)
    public static let bgBase = dynamic(lightHex: 0xFFFFFF, darkHex: 0x000000)
    public static let bgSubtle = dynamic(lightHex: 0xA4A4A4, lightAlpha: 0.05, darkHex: 0xFAFAFA, darkAlpha: 0.04)
    public static let bgSurface = dynamic(lightHex: 0xA4A4A4, lightAlpha: 0.10, darkHex: 0xA4A4A4, darkAlpha: 0.10)
    public static let bgElevated = dynamic(lightHex: 0xFFFFFF, lightAlpha: 0.72, darkHex: 0xFAFAFA, darkAlpha: 0.04)
    public static let bgHovered = dynamic(lightHex: 0xFFFFFF, lightAlpha: 0.16, darkHex: 0xFAFAFA, darkAlpha: 0.02)
    public static let bgInverse = dynamic(lightHex: 0x161616, darkHex: 0xFAFAFA)
    public static let bgDisabled = dynamic(lightHex: 0xA4A4A4, lightAlpha: 0.20, darkHex: 0xA4A4A4, darkAlpha: 0.10)

    // Inks (foreground.*)
    public static let fgPrimary = dynamic(lightHex: 0x161616, darkHex: 0xFAFAFA)
    /// Softened reading ink for multi-line answers and documents so bold spans (`fgPrimary`) stand out without halation on black.
    public static let fgReading = dynamic(lightHex: 0x161616, lightAlpha: 0.90, darkHex: 0xFAFAFA, darkAlpha: 0.90)
    public static let fgSecondary = dynamic(lightHex: 0x161616, lightAlpha: 0.72, darkHex: 0xFAFAFA, darkAlpha: 0.72)
    /// Light 62% keeps 4.5:1 (WCAG body text) on every light surface down to `bgSelected`; dark 56% already clears 5.5:1.
    public static let fgTertiary = dynamic(lightHex: 0x161616, lightAlpha: 0.62, darkHex: 0xFAFAFA, darkAlpha: 0.56)
    public static let fgQuaternary = dynamic(lightHex: 0x161616, lightAlpha: 0.36, darkHex: 0xFAFAFA, darkAlpha: 0.36)
    public static let fgDisabled = dynamic(lightHex: 0x161616, lightAlpha: 0.24, darkHex: 0xFAFAFA, darkAlpha: 0.24)
    public static let fgInverse = dynamic(lightHex: 0xFAFAFA, darkHex: 0x161616)
    /// Clickable file path references and web links inside Markdown answers (Anymorph `sky` family: `agent.sky.solid` / dark `stroke.focus` `sky.400`).
    public static let fgLink = dynamic(lightHex: 0x3E8EF0, darkHex: 0x48A9F5)
    // Categorical chart data only; never use these colors for UI state or controls.
    public static func usageSeries(_ provider: String) -> Color {
        switch provider {
        case "codex": dynamic(lightHex: 0x0B8974, darkHex: 0x33C6A1)
        case "claude": dynamic(lightHex: 0xCC653F, darkHex: 0xEF936B)
        case "antigravity": dynamic(lightHex: 0x8760D5, darkHex: 0xA28AF2)
        case "deepseek": dynamic(lightHex: 0x3265D9, darkHex: 0x589DFF)
        default: dynamic(lightHex: 0x838791, darkHex: 0xAAAEB8)
        }
    }

    /// Categorical colors for member trends, independent of engine identity and weekly ranking.
    public static func usageMember(_ index: Int) -> Color {
        guard index >= 0 else { return fgTertiary }
        return switch index % 10 {
        case 0: usageSeries("codex")
        case 1: usageSeries("antigravity")
        case 2: usageSeries("claude")
        case 3: usageSeries("deepseek")
        case 4: dynamic(lightHex: 0xBD4078, darkHex: 0xF882AC)
        case 5: dynamic(lightHex: 0x997000, darkHex: 0xE5BD43)
        case 6: dynamic(lightHex: 0x137C9D, darkHex: 0x60D5F6)
        case 7: dynamic(lightHex: 0x64822B, darkHex: 0xA8CB68)
        case 8: dynamic(lightHex: 0xA24FB7, darkHex: 0xDC87EE)
        default: fgPrimary
        }
    }

    // Inline code chips inside Markdown answers.
    public static let bgInlineCode = dynamic(lightHex: 0x161616, lightAlpha: 0.06, darkHex: 0xFAFAFA, darkAlpha: 0.10)
    public static let strokeInlineCode = dynamic(lightHex: 0x161616, lightAlpha: 0.04, darkHex: 0xFAFAFA, darkAlpha: 0.06)

    // In-conversation Find monochrome match highlights (inactive match uses soft neutral tint; active uses bgInverse / fgInverse).
    public static let findMatchFill = dynamic(lightHex: 0x161616, lightAlpha: 0.12, darkHex: 0xFAFAFA, darkAlpha: 0.18)
    public static let findMatchStroke = dynamic(lightHex: 0x161616, lightAlpha: 0.18, darkHex: 0xFAFAFA, darkAlpha: 0.24)

    #if os(macOS)
    /// Text selection highlight fill: honors the macOS system highlight color first, and falls back to the
    /// Antigravity-editor ice-blue wash (`#B4D5FE` @ 40%) in light mode only when default Multicolor derives
    /// monochrome gray from `AccentColor` (or when contrast on white would fall below WCAG AA).
    public static var nsTextSelectionBackground: NSColor {
        MorphMacTextSelectionColorBridge.dynamicHighlight
    }

    /// Replaces AppKit's `+selectedTextBackgroundColor` with `nsTextSelectionBackground` so native `NSTextView`s,
    /// field editors, and SwiftUI `.textSelection(.enabled)` honor the system highlight color while safely
    /// correcting monochrome-accent gray in light mode.
    @MainActor
    public static func installLightTextSelectionHighlight() {
        MorphMacTextSelectionColorBridge.installIfNeeded()
    }
    #else
    /// Static selection wash used on iOS when jumping back to a quoted passage without raising text selection handles.
    public static let iosQuoteJumpSelectionFill = dynamic(
        lightHex: MorphTextSelectionStyle.lightHighlight.hex,
        lightAlpha: CGFloat(MorphTextSelectionStyle.lightHighlight.alpha),
        darkHex: 0xFAFAFA,
        darkAlpha: 0.20
    )
    #endif

    // Strokes (stroke.*)
    public static let strokeLight = dynamic(lightHex: 0xA4A4A4, lightAlpha: 0.10, darkHex: 0xA4A4A4, darkAlpha: 0.10)
    public static let strokeBase = dynamic(lightHex: 0xA4A4A4, lightAlpha: 0.20, darkHex: 0xA4A4A4, darkAlpha: 0.15)
    public static let strokeElevated = dynamic(lightHex: 0xA4A4A4, lightAlpha: 0.20, darkHex: 0xA4A4A4, darkAlpha: 0.05)
    public static let strokeStrong = dynamic(lightHex: 0x161616, lightAlpha: 0.72, darkHex: 0xFAFAFA, darkAlpha: 0.72)

    // Shadows: the card's faint lift (Card, 0 2 4 #16161605) and the floating composer's (0 8 28 10%).
    public static let cardShadow = fixed(hex: 0x161616, alpha: 0.02)
    public static let floatShadow = fixed(hex: 0x000000, alpha: 0.10)

    // Grok Bot layout neutrals. Opaque grays, so a selected row on the sidebar never doubles its fill.
    /// Non-vibrancy sidebar columns (iPadOS, Settings navigation) and dark sidebar canvas.
    public static let bgSidebar = dynamic(light: MorphSidebarStyle.light.opaqueBackground, dark: MorphSidebarStyle.dark.opaqueBackground)
    /// 1px hairline separating the sidebar from the main canvas.
    public static let sidebarDivider = dynamic(light: MorphSidebarStyle.light.divider, dark: MorphSidebarStyle.dark.divider)
    /// Selected sidebar tab, thread, room, or settings nav row. Soft translucent tint on light vibrancy; opaque gray on dark.
    public static let sidebarSelected = dynamic(light: MorphSidebarStyle.light.selected, dark: MorphSidebarStyle.dark.selected)
    /// Hovered sidebar row, folder, or footer control.
    public static let sidebarHover = dynamic(light: MorphSidebarStyle.light.hover, dark: MorphSidebarStyle.dark.hover)
    /// Resting fill for the sidebar search field.
    public static let sidebarSearchFill = dynamic(light: MorphSidebarStyle.light.searchFill, dark: MorphSidebarStyle.dark.searchFill)
    /// Selected primary tab (Staff/Space/Team/Code) ink for outline icons and labels: softened charcoal on light, crisp white on dark.
    public static let primaryTabSelectedInk = dynamic(light: MorphChromeStyle.light.primaryTab.selectedInk, dark: MorphChromeStyle.dark.primaryTab.selectedInk)
    /// Selected primary tab ink for solid marks (Staff's face) so its optical weight matches outlined tab icons.
    public static let primaryTabSelectedSolidMarkInk = dynamic(light: MorphChromeStyle.light.primaryTab.selectedSolidMarkInk, dark: MorphChromeStyle.dark.primaryTab.selectedSolidMarkInk)
    /// Selected primary tab pill fill: flat gray matching `sidebarSelected` (`#161616` @ 4.5% on light, `#262626` on dark).
    public static let primaryTabPlateFill = dynamic(light: MorphChromeStyle.light.primaryTab.plateFill, dark: MorphChromeStyle.dark.primaryTab.plateFill)
    /// Settings groups, the composer field and other filled blocks on the base canvas.
    public static let bgGrouped = dynamic(lightHex: 0xF2F2F2, darkHex: 0x161616)
    /// A selected sidebar row or settings section.
    public static let bgSelected = dynamic(lightHex: 0xE7E7E7, darkHex: 0x262626)
    /// A hovered sidebar row or round button.
    public static let bgHover = dynamic(lightHex: 0xEDEDED, darkHex: 0x1C1C1C)
    /// The assistant's bubble.
    public static let bubbleIncoming = dynamic(lightHex: 0xF1F1F1, darkHex: 0x1E1E1E)
    /// The member's bubble and its text.
    public static let bubbleOutgoing = dynamic(lightHex: 0x161616, darkHex: 0x333333)
    public static let bubbleOutgoingText = fixed(hex: 0xFAFAFA)
    /// Cards inside the conversation (drafts to approve, results) and floating round buttons.
    public static let bgCard = dynamic(lightHex: 0xFFFFFF, darkHex: 0x0F0F0F)
    /// Dims the window behind the settings dialog.
    public static let scrim = dynamic(lightHex: 0x000000, lightAlpha: 0.24, darkHex: 0x000000, darkAlpha: 0.55)

    // Controls laid over a photo or screenshot. The image decides the contrast, not the theme, so these stay black
    // and white in both modes.
    public static let mediaBackdrop = Color.black.opacity(0.82)
    public static let mediaShadow = Color.black.opacity(0.35)
    public static let mediaTileHover = Color.black.opacity(0.08)
    public static let mediaChipFill = Color.black.opacity(0.56)
    public static let mediaChipFillHover = Color.black.opacity(0.72)
    public static let mediaChipStroke = Color.white.opacity(0.22)
    public static let mediaInk = Color.white
    public static let mediaInkSecondary = Color.white.opacity(0.92)
    public static let mediaButtonFill = Color.white.opacity(0.14)
    /// Swipe actions on list rows. iOS draws their labels in white, so both stay dark in either appearance.
    /// The action a full swipe runs, such as archive.
    public static let swipePrimary = dynamic(lightHex: 0x161616, darkHex: 0x4A4A4A)
    /// The actions beside it, such as delete or mark as read.
    public static let swipeSecondary = dynamic(lightHex: 0x6E6E6E, darkHex: 0x333333)

    // Codex-style composer
    /// The composer card: crisp white on light, one lifted layer above the canvas on dark.
    public static let composerCard = dynamic(lightHex: 0xFFFFFF, darkHex: 0x0F0F0F)
    /// The recessed context shelf tucked behind the composer card's top edge.
    public static let composerShelf = dynamic(lightHex: 0xF5F5F5, darkHex: 0x0A0A0A)
    /// The card's hairline while the field has focus.
    public static let strokeStrongHairline = dynamic(lightHex: 0xA4A4A4, lightAlpha: 0.38, darkHex: 0xA4A4A4, darkAlpha: 0.26)
    /// The card's soft lift.
    public static let composerShadow = dynamic(lightHex: 0x000000, lightAlpha: 0.045, darkHex: 0x000000, darkAlpha: 0.30)

    // Dropdown menus (MorphDropdown) & Floating Liquid Glass chrome
    /// The menu card: white on light, a step above the composer on dark so it reads as floating.
    public static let menuSurface = dynamic(lightHex: 0xFFFFFF, darkHex: 0x161616)
    /// The row under the pointer or the arrow keys.
    public static let menuHighlight = dynamic(lightHex: 0xEFEFEF, darkHex: 0x262626)
    /// The menu card's outline.
    public static let menuStroke = dynamic(lightHex: 0xA4A4A4, lightAlpha: 0.22, darkHex: 0xFAFAFA, darkAlpha: 0.08)
    /// Hover pill fill inside floating Liquid Glass capsules and buttons.
    public static let glassPillHover = dynamic(light: MorphFloatingGlassStyle.light.pillHoverFill, dark: MorphFloatingGlassStyle.dark.pillHoverFill)
    /// Pressed pill fill inside floating Liquid Glass capsules and buttons.
    public static let glassPillPressed = dynamic(light: MorphFloatingGlassStyle.light.pillPressedFill, dark: MorphFloatingGlassStyle.dark.pillPressedFill)
    /// Hovered or keyboard-focused row plate inside Liquid Glass menus and popovers.
    public static let glassRowHighlight = dynamic(light: MorphFloatingGlassStyle.light.rowHighlightFill, dark: MorphFloatingGlassStyle.dark.rowHighlightFill)
    /// Short inset hairline divider inside Liquid Glass bars.
    public static let glassDivider = dynamic(light: MorphFloatingGlassStyle.light.hairlineDivider, dark: MorphFloatingGlassStyle.dark.hairlineDivider)

    // The only hues in Morph: elevated permission modes in the composer, cautions, and Morph Code thread triage dots.
    // Values mirror Anymorph Design System (`tokens.gen.css`: warning / purple / success / danger).
    /// Full access (Anymorph `foreground.warning.base`).
    public static let accessFull = dynamic(lightHex: 0xDA9500, darkHex: 0xD29100)
    /// Plan (Anymorph `foreground.purple.base` / dark `agent.iris.solid`).
    public static let accessPlan = dynamic(lightHex: 0x626DF5, darkHex: 0x9B8CFF)
    /// A caution, such as a nearly full context window, a running check, or a thread awaiting user action.
    public static var caution: Color { accessFull }
    /// Completed unread Morph Code turn (Anymorph `foreground.success.base` / dark `foreground.success.badge`).
    public static let statusDone = dynamic(lightHex: 0x00BD75, darkHex: 0x00BC74)
    /// Failed Morph Code turn requiring attention (Anymorph `foreground.danger.base`).
    public static let statusError = dynamic(lightHex: 0xF04C5A, darkHex: 0xFF435C)

    /// Semantic dot color for a Morph Code thread's triage state (`nil` for running and calm idle threads).
    public static func codeStatus(_ status: CodeThreadVisualStatus) -> Color? {
        switch status {
        case .awaitingAction: return caution
        case .failed: return statusError
        case .completedUnread: return statusDone
        case .running, .idle: return nil
        }
    }

    private static let codeProjectColorCache: [CodeProjectColor: Color] = {
        var map: [CodeProjectColor: Color] = [:]
        for color in CodeProjectColor.allCases {
            if let lightHex = color.lightHex, let darkHex = color.darkHex {
                map[color] = dynamic(lightHex: lightHex, darkHex: darkHex)
            }
        }
        return map
    }()

    /// Dynamic Light/Dark tint color for a Morph Code project folder icon (`nil` for `.default` monochrome ink).
    public static func codeProjectColor(_ color: CodeProjectColor) -> Color? {
        codeProjectColorCache[color]
    }
}

#if os(macOS)
private enum MorphMacTextSelectionColorBridge {
    private typealias SelectedBackgroundGetter = @convention(c) (AnyObject, Selector) -> NSColor
    private static let selector = #selector(getter: NSColor.selectedTextBackgroundColor)
    private static let lock = NSLock()
    private nonisolated(unsafe) static var originalGetter: SelectedBackgroundGetter?

    static let dynamicHighlight: NSColor = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let fallback = originalSelectedTextBackgroundColor()
        var resolved = fallback
        var srgbComponents: MorphTextSelectionStyle.SystemColorComponents?
        appearance.performAsCurrentDrawingAppearance {
            if let srgb = fallback.usingColorSpace(.sRGB) {
                resolved = srgb
                srgbComponents = MorphTextSelectionStyle.SystemColorComponents(
                    red: Double(srgb.redComponent),
                    green: Double(srgb.greenComponent),
                    blue: Double(srgb.blueComponent),
                    alpha: Double(srgb.alphaComponent)
                )
            }
        }
        guard !isDark, let spec = MorphTextSelectionStyle.resolved(isDark: false).textBackground else {
            return resolved
        }
        let hasExplicitAccent = CFPreferencesCopyAppValue("AppleAccentColor" as CFString, kCFPreferencesAnyApplication) != nil
        let hasExplicitHighlight = CFPreferencesCopyAppValue("AppleHighlightColor" as CFString, kCFPreferencesAnyApplication) != nil
        if let srgbComponents,
           MorphTextSelectionStyle.shouldUseLightFallback(
               systemColor: srgbComponents,
               hasExplicitUserAccent: hasExplicitAccent,
               hasExplicitUserHighlight: hasExplicitHighlight
           ) {
            return NSColor(
                srgbRed: CGFloat((spec.hex >> 16) & 0xFF) / 255.0,
                green: CGFloat((spec.hex >> 8) & 0xFF) / 255.0,
                blue: CGFloat(spec.hex & 0xFF) / 255.0,
                alpha: CGFloat(spec.alpha)
            )
        }
        return resolved
    }

    private static func originalSelectedTextBackgroundColor() -> NSColor {
        lock.lock()
        let getter = originalGetter
        lock.unlock()
        if let getter {
            return getter(NSColor.self, selector)
        }
        return NSColor.selectedTextBackgroundColor
    }

    @MainActor
    static func installIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        guard originalGetter == nil else { return }
        guard let method = class_getClassMethod(NSColor.self, selector) else {
            assertionFailure("NSColor no longer has +selectedTextBackgroundColor")
            return
        }
        let imp = method_getImplementation(method)
        originalGetter = unsafeBitCast(imp, to: SelectedBackgroundGetter.self)
        let replacement: @convention(block) (AnyObject) -> NSColor = { _ in
            MorphMacTextSelectionColorBridge.dynamicHighlight
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }
}
#endif

// MARK: - 2. Typography (system font: SF Pro with the system's Korean fallback, base 400 / emphasis 500 / strong 600)

public enum AnymorphFontWeight {
    case base      // 400
    case emphasis  // 500
    case strong    // 600

    var swiftUIWeight: Font.Weight {
        switch self {
        case .base: return .regular
        case .emphasis: return .medium
        case .strong: return .semibold
        }
    }
}

public enum AnymorphTypeScale: Hashable, Sendable {
    case display   // 36 / 44
    case title     // 24 / 32
    case headline  // 20 / 28
    case subhead   // 17 / 25
    case body      // 15 / 24
    case callout   // 14 / 21
    case footnote  // 13 / 18
    case caption   // 12 / 16

    public var size: CGFloat {
        switch self {
        case .display: return 36
        case .title: return 24
        case .headline: return 20
        case .subhead: return 17
        case .body: return 15
        case .callout: return 14
        case .footnote: return 13
        case .caption: return 12
        }
    }

    public var lineSpacing: CGFloat {
        switch self {
        case .display: return 5
        case .title: return 4
        case .headline: return 4
        case .subhead: return 4
        case .body: return 6.5
        case .callout: return 6
        case .footnote: return 3
        case .caption: return 2
        }
    }
}

/// The system font (SF Pro, with Apple SD Gothic Neo for Korean) at its own spacing, the way native Mac and iPhone
/// apps and T3 Code draw text.
public enum AnymorphFonts {
    /// The scale's font, or one `sizeScale` times as large rounded to whole points.
    public static func font(
        _ scale: AnymorphTypeScale,
        weight: AnymorphFontWeight = .base,
        monospaced: Bool = false,
        sizeScale: CGFloat = 1
    ) -> Font {
        let size = (scale.size * sizeScale).rounded()
        if monospaced {
            return .system(size: size, weight: weight.swiftUIWeight, design: .monospaced)
        }
        return .system(size: size, weight: weight.swiftUIWeight)
    }

    /// The smallest size any text may draw at: Apple's legibility floor, 11 points on iPhone and iPad and 10 on the Mac.
    /// Tight spots (count badges, avatar initials) go down to this, never below.
    public static var minimumLegibleSize: CGFloat {
        #if os(iOS)
        11
        #else
        10
        #endif
    }
}

extension EnvironmentValues {
    /// How much larger than its type scale `anymorphText` draws, 1 everywhere but the lists that
    /// `morphListTextSize()` enlarges.
    @Entry var anymorphTextScale: CGFloat = 1
}

extension View {
    /// A sidebar list's type on iPhone and iPad, slightly larger than on the Mac so a 14-point thread title reads at
    /// 16 points, the size touch lists use. The Mac keeps the type scale.
    func morphListTextSize() -> some View {
        #if os(iOS)
        environment(\.anymorphTextScale, 1.15)
        #else
        self
        #endif
    }
}

public struct AnymorphTextModifier: ViewModifier {
    let scale: AnymorphTypeScale
    let weight: AnymorphFontWeight
    let color: Color
    let tabular: Bool
    let monospaced: Bool
    @Environment(\.anymorphTextScale) private var textScale

    public func body(content: Content) -> some View {
        let base = content
            .font(AnymorphFonts.font(scale, weight: weight, monospaced: monospaced, sizeScale: textScale))
            .lineSpacing(scale.lineSpacing)
            .foregroundStyle(color)
        if tabular {
            base.monospacedDigit()
        } else {
            base
        }
    }
}

public extension View {
    func anymorphText(
        _ scale: AnymorphTypeScale,
        weight: AnymorphFontWeight = .base,
        color: Color = AnymorphColor.fgPrimary,
        tabular: Bool = false,
        monospaced: Bool = false
    ) -> some View {
        modifier(AnymorphTextModifier(scale: scale, weight: weight, color: color, tabular: tabular, monospaced: monospaced))
    }
}

@MainActor
public extension Text {
    /// Text that changes weight with its state (a selected tab, a toggled option, your own reaction) while keeping
    /// the width it has at `heldWeight`, the heaviest weight it takes. Selecting it never shifts its neighbours.
    func anymorphText(
        _ scale: AnymorphTypeScale,
        weight: AnymorphFontWeight,
        holdingWidthAt heldWeight: AnymorphFontWeight,
        color: Color = AnymorphColor.fgPrimary,
        tabular: Bool = false,
        alignment: Alignment = .center
    ) -> some View {
        ZStack(alignment: alignment) {
            self
                .anymorphText(scale, weight: heldWeight, tabular: tabular)
                .hidden()
            self
                .anymorphText(scale, weight: weight, color: color, tabular: tabular)
        }
    }
}

// MARK: - Radius Tokens

/// Corner radii, one step per size. Shapes use these instead of loose numbers so neighbouring controls match.
public enum AnymorphRadius {
    /// Small squares such as the stop glyph.
    public static let xxs: CGFloat = 2
    /// Badges and chips.
    public static let xs: CGFloat = 4
    public static let sm: CGFloat = 6
    /// Rows, thumbnails, small plates.
    public static let md: CGFloat = 8
    /// Inputs and compact cards.
    public static let lg: CGFloat = 10
    public static let xl: CGFloat = 12
    /// Cards in a conversation and the dropdown menus.
    public static let xxl: CGFloat = 14
    /// Large plates and dialogs.
    public static let xxxl: CGFloat = 16
    public static let round: CGFloat = 18
    /// The composer card.
    public static let panel: CGFloat = 22
}

// MARK: - 3. Motion Tokens (motion.md — Material 3 curves at Anymorph timings)

public enum AnymorphMotion {
    public static let instant: Animation = .timingCurve(0.2, 0, 0, 1, duration: 0.10)
    public static let fast: Animation = .timingCurve(0.2, 0, 0, 1, duration: 0.15)
    public static let base: Animation = .timingCurve(0.05, 0.7, 0.1, 1, duration: 0.20)
    /// Codex-style critically damped upward glide when submitting a prompt from the composer.
    public static let submit: Animation = .smooth(duration: 0.30, extraBounce: 0)
}

/// Frame-0 insertion transition for newly submitted prompts and live turn status rows.
/// Animates opacity and a gentle vertical rise on insertion only (removal is instant so optimistic -> stored
/// handoffs never flicker), avoiding `scaleEffect` on selectable text to prevent subpixel glyph snapping.
public struct MorphSubmitRiseTransition: Transition {
    public let distance: CGFloat

    public init(distance: CGFloat = 16) {
        self.distance = distance
    }

    public func body(content: Content, phase: TransitionPhase) -> some View {
        let isInserting = phase == .willAppear
        content
            .opacity(isInserting ? 0 : 1)
            .offset(y: isInserting ? distance : 0)
    }
}

public extension Transition where Self == MorphSubmitRiseTransition {
    static func morphSubmitRise(distance: CGFloat = 16) -> MorphSubmitRiseTransition {
        MorphSubmitRiseTransition(distance: distance)
    }
}

public extension AnyTransition {
    /// Zero-duration opacity removal for macOS stack-based sidebar rows so rising siblings never overlap departing text.
    static var morphSidebarRowRemoval: AnyTransition {
        .opacity.animation(.linear(duration: 0))
    }

    /// Non-overlapping transition for macOS `LazyVStack`/`VStack` sidebar rows: removal vanishes on frame 0 while
    /// siblings glide up to close the gap, and insertion fades in once siblings have opened space.
    static func morphSidebarRow(reduceMotion: Bool = false) -> AnyTransition {
        if reduceMotion { return .identity }
        return .asymmetric(
            insertion: .opacity.animation(AnymorphMotion.instant.delay(0.06)),
            removal: .morphSidebarRowRemoval
        )
    }
}

/// Smooth upward glide when a newly submitted prompt or live turn status rises into the conversation
/// from the composer, matching Codex Desktop's tactile submit feel while honoring Reduce Motion.
public struct MorphSubmitRiseModifier: ViewModifier {
    let distance: CGFloat
    let initialScale: CGFloat
    let delay: Double
    let anchor: UnitPoint
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    public init(
        distance: CGFloat = 16,
        initialScale: CGFloat = 1.0,
        delay: Double = 0,
        anchor: UnitPoint = .bottomTrailing
    ) {
        self.distance = distance
        self.initialScale = initialScale
        self.delay = delay
        self.anchor = anchor
    }

    public func body(content: Content) -> some View {
        let needsScale = initialScale != 1.0
        content
            .opacity(appeared ? 1 : 0)
            .offset(y: (appeared || reduceMotion) ? 0 : distance)
            .scaleEffect((appeared || reduceMotion || !needsScale) ? 1 : initialScale, anchor: anchor)
            .onAppear {
                guard !appeared else { return }
                if reduceMotion {
                    withAnimation(AnymorphMotion.fast) {
                        appeared = true
                    }
                } else {
                    withAnimation(delay > 0 ? AnymorphMotion.submit.delay(delay) : AnymorphMotion.submit) {
                        appeared = true
                    }
                }
            }
    }
}

public extension View {
    /// Glides a freshly submitted prompt or live status gently upward into place from the composer.
    func morphSubmitRise(
        distance: CGFloat = 16,
        initialScale: CGFloat = 1.0,
        delay: Double = 0,
        anchor: UnitPoint = .bottomTrailing
    ) -> some View {
        modifier(MorphSubmitRiseModifier(distance: distance, initialScale: initialScale, delay: delay, anchor: anchor))
    }
}

// MARK: - 4. Official Anymorph Logo Mark (public/anymorph_logo.svg — 3-diamond geometry)

public struct AnymorphLogoMark: View {
    public var width: CGFloat
    public var color: Color

    public init(width: CGFloat = 22, color: Color = AnymorphColor.fgPrimary) {
        self.width = width
        self.color = color
    }

    /// Left, top and right diamonds of the official mark, scaled into `size`.
    static func diamondPaths(in size: CGSize) -> [Path] {
        let sx = size.width / 27.0
        let sy = size.height / 19.6216
        func diamond(_ pts: [(CGFloat, CGFloat)]) -> Path {
            var p = Path()
            guard let first = pts.first else { return p }
            p.move(to: CGPoint(x: first.0 * sx, y: first.1 * sy))
            for pt in pts.dropFirst() {
                p.addLine(to: CGPoint(x: pt.0 * sx, y: pt.1 * sy))
            }
            p.closeSubpath()
            return p
        }
        return [
            diamond([(12.2422, 13.5), (6.1211, 19.6211), (0, 13.5), (6.1211, 7.3779)]),
            diamond([(19.6211, 6.1221), (13.499, 12.2432), (7.3779, 6.1221), (13.499, 0)]),
            diamond([(27, 13.5), (20.8779, 19.6221), (14.7568, 13.5), (20.8779, 7.3789)]),
        ]
    }

    public var body: some View {
        Canvas { ctx, size in
            for path in Self.diamondPaths(in: size) {
                ctx.fill(path, with: .color(color))
            }
        }
        .frame(width: width, height: width * (19.6216 / 27.0))
        .accessibilityLabel("Anymorph")
    }
}

// MARK: - 5. MorphPalette (local time labels)

public enum MorphPalette {
    /// Thread-safe cache of ICU date formatters and recently parsed ISO-8601 timestamps so SwiftUI list redraws
    /// never allocate throwaway DateFormatters per row.
    private final class FormatterStore: @unchecked Sendable {
        static let shared = FormatterStore()
        private let lock = NSLock()
        private var parsedCache: [String: Date] = [:]
        private let maxCacheCount = 512

        private let isoWithFraction: ISO8601DateFormatter
        private let isoPlain: ISO8601DateFormatter
        private let dayOnly: DateFormatter
        private let koHHmm: DateFormatter
        private let koMonthDayHHmm: DateFormatter
        private let koMonthDayEEEE: DateFormatter
        private let koAmPm: DateFormatter
        private let koMonthDayE: DateFormatter
        private let koYearMonthDayE: DateFormatter
        private let koMonthDay: DateFormatter
        private let koYearMonthDay: DateFormatter
        private let koMonthDayEHHmm: DateFormatter

        private let enHHmm: DateFormatter
        private let enMonthDayHHmm: DateFormatter
        private let enMonthDayEEEE: DateFormatter
        private let enAmPm: DateFormatter
        private let enMonthDayE: DateFormatter
        private let enYearMonthDayE: DateFormatter
        private let enMonthDay: DateFormatter
        private let enYearMonthDay: DateFormatter
        private let enMonthDayEHHmm: DateFormatter

        private static func makeFormatter(_ format: String, locale: String = "ko_KR") -> DateFormatter {
            let f = DateFormatter()
            f.locale = Locale(identifier: locale)
            f.timeZone = .autoupdatingCurrent
            f.dateFormat = format
            return f
        }

        private init() {
            let wf = ISO8601DateFormatter()
            wf.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            self.isoWithFraction = wf

            let pl = ISO8601DateFormatter()
            pl.formatOptions = [.withInternetDateTime]
            self.isoPlain = pl

            self.dayOnly = Self.makeFormatter("yyyy-MM-dd", locale: "en_US_POSIX")
            self.koHHmm = Self.makeFormatter("HH:mm", locale: "ko_KR")
            self.koMonthDayHHmm = Self.makeFormatter(L("MMM d, HH:mm"), locale: "ko_KR")
            self.koMonthDayEEEE = Self.makeFormatter(L("EEEE, MMM d"), locale: "ko_KR")
            self.koAmPm = Self.makeFormatter("a h:mm", locale: "ko_KR")
            self.koMonthDayE = Self.makeFormatter(L("E, MMM d"), locale: "ko_KR")
            self.koYearMonthDayE = Self.makeFormatter(L("E, MMM d, yyyy"), locale: "ko_KR")
            self.koMonthDay = Self.makeFormatter(L("MMM d"), locale: "ko_KR")
            self.koYearMonthDay = Self.makeFormatter(L("MMM d, yyyy"), locale: "ko_KR")
            self.koMonthDayEHHmm = Self.makeFormatter(L("E, MMM d, HH:mm"), locale: "ko_KR")

            self.enHHmm = Self.makeFormatter("HH:mm", locale: "en_US")
            self.enMonthDayHHmm = Self.makeFormatter("MMM d HH:mm", locale: "en_US")
            self.enMonthDayEEEE = Self.makeFormatter(L("EEEE, MMM d"), locale: "en_US")
            self.enAmPm = Self.makeFormatter("h:mm a", locale: "en_US")
            self.enMonthDayE = Self.makeFormatter("EEE, MMM d", locale: "en_US")
            self.enYearMonthDayE = Self.makeFormatter("EEE, MMM d, yyyy", locale: "en_US")
            self.enMonthDay = Self.makeFormatter(L("MMM d"), locale: "en_US")
            self.enYearMonthDay = Self.makeFormatter(L("MMM d, yyyy"), locale: "en_US")
            self.enMonthDayEHHmm = Self.makeFormatter("EEE, MMM d HH:mm", locale: "en_US")
        }

        func parseDate(_ iso: String) -> Date? {
            guard !iso.isEmpty else { return nil }
            lock.lock()
            defer { lock.unlock() }
            if let hit = parsedCache[iso] { return hit }
            let parsed: Date?
            if let d = isoWithFraction.date(from: iso) {
                parsed = d
            } else if let d = isoPlain.date(from: iso) {
                parsed = d
            } else if iso.count >= 10 {
                parsed = dayOnly.date(from: String(iso.prefix(10)))
            } else {
                parsed = nil
            }
            if let parsed {
                if parsedCache.count >= maxCacheCount {
                    parsedCache.removeAll(keepingCapacity: true)
                }
                parsedCache[iso] = parsed
            }
            return parsed
        }

        func isoString(from date: Date) -> String {
            lock.lock()
            defer { lock.unlock() }
            return isoPlain.string(from: date)
        }

        func formatTimeLabel(_ date: Date) -> String {
            let isKo = MorphLocalization.isKorean
            lock.lock()
            defer { lock.unlock() }
            return Calendar.autoupdatingCurrent.isDateInToday(date)
                ? (isKo ? koHHmm : enHHmm).string(from: date)
                : (isKo ? koMonthDayHHmm : enMonthDayHHmm).string(from: date)
        }

        func formatDayLabel(_ date: Date) -> String {
            let calendar = Calendar.autoupdatingCurrent
            if calendar.isDateInToday(date) { return L("Today") }
            if calendar.isDateInYesterday(date) { return L("Yesterday") }
            let isKo = MorphLocalization.isKorean
            lock.lock()
            defer { lock.unlock() }
            return (isKo ? koMonthDayEEEE : enMonthDayEEEE).string(from: date)
        }

        func formatChatTimeLabel(_ date: Date) -> String {
            let calendar = Calendar.autoupdatingCurrent
            let isKo = MorphLocalization.isKorean
            lock.lock()
            defer { lock.unlock() }
            let clock = (isKo ? koAmPm : enAmPm).string(from: date)
            if calendar.isDateInToday(date) { return L("Today %@", clock) }
            if calendar.isDateInYesterday(date) { return L("Yesterday %@", clock) }
            let day = calendar.isDate(date, equalTo: Date(), toGranularity: .year)
                ? (isKo ? koMonthDayE : enMonthDayE).string(from: date)
                : (isKo ? koYearMonthDayE : enYearMonthDayE).string(from: date)
            return "\(day) \(clock)"
        }

        func formatDateLabel(_ date: Date) -> String {
            let calendar = Calendar.autoupdatingCurrent
            let isKo = MorphLocalization.isKorean
            lock.lock()
            defer { lock.unlock() }
            return calendar.isDate(date, equalTo: Date(), toGranularity: .year)
                ? (isKo ? koMonthDay : enMonthDay).string(from: date)
                : (isKo ? koYearMonthDay : enYearMonthDay).string(from: date)
        }

        func formatListTimeLabel(_ date: Date) -> String {
            let calendar = Calendar.autoupdatingCurrent
            if calendar.isDateInToday(date) {
                let isKo = MorphLocalization.isKorean
                lock.lock()
                defer { lock.unlock() }
                return (isKo ? koHHmm : enHHmm).string(from: date)
            }
            if calendar.isDateInYesterday(date) { return L("Yesterday") }
            return formatDateLabel(date)
        }

        func formatScheduledRunTime(_ date: Date) -> String {
            let calendar = Calendar.autoupdatingCurrent
            let isKo = MorphLocalization.isKorean
            lock.lock()
            defer { lock.unlock() }
            let clock = (isKo ? koHHmm : enHHmm).string(from: date)
            if calendar.isDateInToday(date) { return L("Today %@", clock) }
            if calendar.isDateInTomorrow(date) { return L("Tomorrow %@", clock) }
            if calendar.isDateInYesterday(date) { return L("Yesterday %@", clock) }
            return (isKo ? koMonthDayEHHmm : enMonthDayEHHmm).string(from: date)
        }

        func formatScheduledRunDay(_ date: Date) -> String {
            let calendar = Calendar.autoupdatingCurrent
            if calendar.isDateInToday(date) || calendar.isDateInTomorrow(date) {
                return formatScheduledRunTime(date)
            }
            let isKo = MorphLocalization.isKorean
            lock.lock()
            defer { lock.unlock() }
            return (isKo ? koMonthDayE : enMonthDayE).string(from: date)
        }
    }

    public static func parseDate(_ iso: String) -> Date? {
        FormatterStore.shared.parseDate(iso)
    }

    public static func isoString(from date: Date) -> String {
        FormatterStore.shared.isoString(from: date)
    }

    /// "14:05" today, "11월 24일 14:05" on other days, in the device time zone.
    public static func timeLabel(_ iso: String) -> String {
        guard let date = parseDate(iso) else { return iso }
        return FormatterStore.shared.formatTimeLabel(date)
    }

    /// "14:05" today, "11월 24일 14:05" on other days, directly from a Date without ISO round-tripping.
    public static func timeLabel(for date: Date) -> String {
        FormatterStore.shared.formatTimeLabel(date)
    }

    /// "오늘", "어제" or "11월 24일 월요일" for conversation day separators.
    public static func dayLabel(_ date: Date) -> String {
        FormatterStore.shared.formatDayLabel(date)
    }

    /// The centered time line Grok Bot puts where a conversation pauses:
    /// "오늘 오후 4:43", "어제 오전 9:12", "11월 24일 (월) 오후 4:43".
    public static func chatTimeLabel(_ date: Date) -> String {
        FormatterStore.shared.formatChatTimeLabel(date)
    }

    /// Sidebar row time: "16:43" today, "어제", "11월 24일" before that.
    public static func listTimeLabel(_ iso: String) -> String {
        guard let date = parseDate(iso) else { return "" }
        return FormatterStore.shared.formatListTimeLabel(date)
    }

    /// "11월 25일" for document metadata.
    public static func dateLabel(_ iso: String) -> String {
        guard let date = parseDate(iso) else { return iso }
        return FormatterStore.shared.formatDateLabel(date)
    }

    /// "11월 25일" directly from a Date without ISO round-tripping.
    public static func dateLabel(for date: Date) -> String {
        FormatterStore.shared.formatDateLabel(date)
    }

    /// "오늘 09:00", "내일 09:00", "어제 18:00" or "12월 3일 (목) 09:00", in this device's time zone.
    public static func scheduledRunTime(_ iso: String?) -> String? {
        guard let iso, let date = parseDate(iso) else { return nil }
        return FormatterStore.shared.formatScheduledRunTime(date)
    }

    /// Today/tomorrow with time, later days by date alone ("12월 4일 (금)").
    public static func scheduledRunDay(_ iso: String?) -> String? {
        guard let iso, let date = parseDate(iso) else { return nil }
        return FormatterStore.shared.formatScheduledRunDay(date)
    }
}

public extension AnymorphTypeScale {
    /// Conversation and document reading size: 14pt on macOS (matching T3 Code's `text-sm` and giving `h3` 15pt /
    /// `h2` 17pt / `h1` 20pt three distinct heading steps above prose) and 15pt on iOS for mobile legibility.
    static var reading: AnymorphTypeScale {
        #if os(iOS)
        .body
        #else
        .callout
        #endif
    }
}


// MARK: - 6. ButtonV2 (button/v2.tsx & v2.css.ts)

public enum AnymorphButtonSize {
    case lg      // 40pt, r10, body 15pt medium — page header actions
    case md      // 32pt, r8, footnote 13pt medium — panels, filters, cards
    case inline  // 24pt, r6, footnote 13pt regular — row micro-actions

    var height: CGFloat {
        switch self {
        case .lg: return 40
        case .md: return 32
        case .inline: return 24
        }
    }

    var radius: CGFloat {
        switch self {
        case .lg: return 10
        case .md: return 8
        case .inline: return 6
        }
    }

    var hPad: CGFloat {
        switch self {
        case .lg: return 16
        case .md: return 10
        case .inline: return 8
        }
    }

    var typeScale: AnymorphTypeScale {
        switch self {
        case .lg: return .body
        case .md, .inline: return .footnote
        }
    }

    var weight: AnymorphFontWeight {
        switch self {
        case .lg, .md: return .emphasis
        case .inline: return .base
        }
    }
}

public enum AnymorphButtonAppearance {
    case solid      // the single primary action: inverse fill
    case light      // other actions: outlined elevated box
    case secondary  // muted fill
    case ghost      // no box at rest; an icon-only ghost gets a plate on hover
}

/// ButtonV2 in one tone. Morph has no colored (negative or accent) buttons; the label says what happens.
public struct AnymorphButtonStyle: ButtonStyle {
    public let size: AnymorphButtonSize
    public let appearance: AnymorphButtonAppearance
    public let iconOnly: Bool

    @Environment(\.isEnabled) private var isEnabled

    public init(
        size: AnymorphButtonSize = .md,
        appearance: AnymorphButtonAppearance = .light,
        iconOnly: Bool = false
    ) {
        self.size = size
        self.appearance = appearance
        self.iconOnly = iconOnly
    }

    public func makeBody(configuration: Configuration) -> some View {
        AnymorphButtonInner(
            configuration: configuration,
            size: size,
            appearance: appearance,
            iconOnly: iconOnly,
            isEnabled: isEnabled
        )
    }

    private struct AnymorphButtonInner: View {
        let configuration: Configuration
        let size: AnymorphButtonSize
        let appearance: AnymorphButtonAppearance
        let iconOnly: Bool
        let isEnabled: Bool
        @State private var hovered = false

        var body: some View {
            configuration.label
                .font(AnymorphFonts.font(size.typeScale, weight: size.weight))
                .lineLimit(1)
                .foregroundStyle(foregroundColor)
                .padding(.horizontal, iconOnly ? 0 : size.hPad)
                .frame(minWidth: iconOnly ? size.height : nil)
                .frame(height: size.height)
                .background(
                    RoundedRectangle(cornerRadius: size.radius, style: .continuous)
                        .fill(backgroundColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: size.radius, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: 1)
                )
                .opacity(solidOpacity)
                .scaleEffect(isEnabled && configuration.isPressed ? 0.97 : 1.0)
                .animation(AnymorphMotion.instant, value: configuration.isPressed)
                .animation(AnymorphMotion.fast, value: hovered)
                .contentShape(RoundedRectangle(cornerRadius: size.radius, style: .continuous))
                .onHover { hovering in hovered = hovering }
                .morphPointerCursor()
        }

        private var active: Bool {
            hovered || configuration.isPressed
        }

        private var solidOpacity: Double {
            guard isEnabled, appearance == .solid else { return 1.0 }
            if configuration.isPressed { return 0.85 }
            return hovered ? 0.92 : 1.0
        }

        private var backgroundColor: Color {
            guard isEnabled else {
                switch appearance {
                case .solid: return AnymorphColor.bgDisabled
                case .light, .secondary: return AnymorphColor.bgSubtle
                case .ghost: return .clear
                }
            }
            switch appearance {
            case .solid:
                return AnymorphColor.bgInverse
            case .light:
                if configuration.isPressed { return AnymorphColor.bgSurface }
                return hovered ? AnymorphColor.bgSubtle : AnymorphColor.bgElevated
            case .secondary:
                return configuration.isPressed ? AnymorphColor.bgHovered : AnymorphColor.bgSurface
            case .ghost:
                // A labeled ghost deepens its label only; an icon-only ghost needs the plate to read as a button.
                guard iconOnly else { return .clear }
                if configuration.isPressed { return AnymorphColor.bgHovered }
                return hovered ? AnymorphColor.bgSurface : .clear
            }
        }

        private var borderColor: Color {
            guard isEnabled else {
                return appearance == .light || appearance == .secondary ? AnymorphColor.strokeLight : .clear
            }
            switch appearance {
            case .light: return AnymorphColor.strokeBase
            case .secondary: return active ? AnymorphColor.strokeBase : .clear
            case .solid, .ghost: return .clear
            }
        }

        private var foregroundColor: Color {
            guard isEnabled else {
                // A disabled solid takes the page ground as ink, so its label sinks into the faint box.
                return appearance == .solid ? AnymorphColor.bgBase : AnymorphColor.fgDisabled
            }
            switch appearance {
            case .solid: return AnymorphColor.fgInverse
            case .light: return AnymorphColor.fgPrimary
            case .secondary, .ghost: return active ? AnymorphColor.fgPrimary : AnymorphColor.fgSecondary
            }
        }
    }
}

public extension View {
    /// Shows a pointing-hand cursor on macOS while enabled, returning to the default arrow when disabled.
    func morphPointerCursor(_ active: Bool = true) -> some View {
        modifier(MorphPointerCursorModifier(active: active))
    }

    func anymorphButton(
        size: AnymorphButtonSize = .md,
        appearance: AnymorphButtonAppearance = .light,
        iconOnly: Bool = false
    ) -> some View {
        self.buttonStyle(AnymorphButtonStyle(size: size, appearance: appearance, iconOnly: iconOnly))
            .modifier(MorphButtonFocus(radius: size.radius, usesFill: iconOnly && appearance == .ghost))
    }
}

/// Keep keyboard focus visible without the large macOS default halo.
private struct MorphButtonFocus: ViewModifier {
    let radius: CGFloat
    var usesFill = false
    #if os(macOS)
    @FocusState private var focused: Bool
    @Environment(\.colorSchemeContrast) private var contrast
    #endif

    func body(content: Content) -> some View {
        #if os(macOS)
        content
            .focused($focused)
            .focusEffectDisabled(contrast == .standard)
            .background {
                if usesFill && focused && contrast == .standard {
                    RoundedRectangle(cornerRadius: radius, style: .continuous).fill(AnymorphColor.bgSurface)
                }
            }
            .overlay {
                if !usesFill && focused && contrast == .standard {
                    RoundedRectangle(cornerRadius: radius + 2, style: .continuous)
                        .strokeBorder(AnymorphColor.strokeStrong, lineWidth: 1)
                        .padding(-2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        #else
        content
        #endif
    }
}

struct MorphEmptyState: View {
    let symbol: String
    let title: String
    var detail: String? = nil

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 22))
                .foregroundStyle(AnymorphColor.fgTertiary)
                .accessibilityHidden(true)
            Text(title)
                .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgSecondary)
            if let detail {
                Text(detail)
                    .anymorphText(.footnote, color: AnymorphColor.fgTertiary)
                    .frame(maxWidth: 380)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
    }
}

struct MorphSheetNavigationButton: View {
    var back = false
    let action: () -> Void

    var body: some View {
        let label = back ? L("Back") : L("Close")
        Button(action: action) {
            Image(systemName: back ? "chevron.backward" : "xmark")
                .font(.system(size: 12, weight: .semibold))
        }
        .anymorphButton(size: .md, appearance: .ghost, iconOnly: true)
        .accessibilityLabel(label)
        .help(label)
    }
}

struct MorphSheetHeader: View {
    let title: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .anymorphText(.subhead, weight: .strong, color: AnymorphColor.fgPrimary)
            Spacer(minLength: 4)
            MorphSheetNavigationButton(action: onDismiss)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 52)
    }
}

// MARK: - 7. Badge (badge — 4px radius, 20pt minimum height)

/// A state or category label in the neutral fill. The word carries the meaning; there are no status hues.
public struct AnymorphBadge: View {
    public let text: String

    public init(_ text: String) {
        self.text = text
    }

    public var body: some View {
        Text(text)
            .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary, tabular: true)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .frame(minHeight: 20)
            .background(RoundedRectangle(cornerRadius: AnymorphRadius.xs, style: .continuous).fill(AnymorphColor.bgSurface))
    }
}

// MARK: - 8. Card (card — default and chat, sections layout)

public enum AnymorphCardVariant {
    /// Card default: r12, background.elevated, stroke.elevated and the faint lift. Settings groups.
    case standard
    /// Card chat: Grok Bot's r16 card inside a conversation, a shade above the canvas in dark mode.
    case chat
}

/// A card in the sections layout: the content draws its own rows and insets, the card only frames them.
public struct AnymorphCard<Content: View>: View {
    private let variant: AnymorphCardVariant
    private let content: Content
    @Environment(\.colorScheme) private var colorScheme

    public init(_ variant: AnymorphCardVariant = .standard, @ViewBuilder content: () -> Content) {
        self.variant = variant
        self.content = content()
    }

    public var body: some View {
        let radius: CGFloat = variant == .chat ? 16 : 12
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(variant == .chat ? AnymorphColor.bgCard : AnymorphColor.bgElevated))
            .clipShape(shape)
            .overlay(shape.strokeBorder(variant == .chat ? AnymorphColor.strokeBase : AnymorphColor.strokeElevated, lineWidth: 1))
            .shadow(
                color: colorScheme == .light ? (variant == .chat ? Color.black.opacity(0.04) : AnymorphColor.cardShadow) : .clear,
                radius: variant == .chat ? 6 : 2, x: 0, y: 2
            )
    }
}


private struct MorphPointerCursorModifier: ViewModifier {
    let active: Bool
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        #if os(macOS)
        content.pointerStyle(active && isEnabled ? .link : .default)
        #else
        content
        #endif
    }
}

/// Plain button style that shows a pointing-hand cursor on macOS while enabled.
public struct MorphPlainButtonStyle: ButtonStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .morphPointerCursor()
    }
}

public extension ButtonStyle where Self == MorphPlainButtonStyle {
    static var morphPlain: MorphPlainButtonStyle { MorphPlainButtonStyle() }
}

// MARK: - 9. Underline Tabs & Segment Control (tabs, segment-control)

/// Underline tabs: callout at the emphasis weight in both states, so selecting a tab never shifts its width;
/// tertiary at rest, primary when selected, with a 2pt primary bar over the row's base hairline.
public struct AnymorphUnderlineTabs<Item: Identifiable & Hashable>: View {
    public let items: [Item]
    @Binding public var selection: Item
    public let title: (Item) -> String
    public let count: (Item) -> Int?
    private let showsZeroCounts: Bool
    @Namespace private var tabNamespace

    public init(
        items: [Item],
        selection: Binding<Item>,
        title: @escaping (Item) -> String,
        showsZeroCounts: Bool = false,
        count: @escaping (Item) -> Int? = { _ in nil }
    ) {
        self.items = items
        self._selection = selection
        self.title = title
        self.count = count
        self.showsZeroCounts = showsZeroCounts
    }

    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(items) { item in
                    let isSelected = selection == item
                    Button {
                        guard selection != item else { return }
                        selection = item
                    } label: {
                        VStack(spacing: 0) {
                            HStack(spacing: 6) {
                                Text(title(item))
                                    .anymorphText(
                                        .callout,
                                        weight: .emphasis,
                                        color: isSelected ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary
                                    )
                                if let c = count(item), c > 0 || (showsZeroCounts && c == 0) {
                                    Text("\(c)")
                                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.top, 10)
                            .padding(.bottom, 8)

                            ZStack {
                                Color.clear.frame(height: 2)
                                if isSelected {
                                    Rectangle()
                                        .fill(AnymorphColor.fgPrimary)
                                        .frame(height: 2)
                                        .matchedGeometryEffect(id: "underline-tab", in: tabNamespace)
                                }
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.morphPlain)
                }
            }
            .animation(AnymorphMotion.fast, value: selection)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(AnymorphColor.strokeBase)
                .frame(height: 1)
        }
    }
}

/// Segment control (md, 32pt): a bordered r10 frame with a surface plate sliding under the selected segment.
/// Labels are callout, primary at the emphasis weight when selected and quaternary otherwise.
public struct AnymorphSegmentControl<Item: Identifiable & Hashable>: View {
    public let items: [Item]
    @Binding public var selection: Item
    public let label: (Item) -> String
    public let badgeCount: (Item) -> Int?
    @Namespace private var segmentNamespace

    public init(
        items: [Item],
        selection: Binding<Item>,
        label: @escaping (Item) -> String,
        badgeCount: @escaping (Item) -> Int? = { _ in nil }
    ) {
        self.items = items
        self._selection = selection
        self.label = label
        self.badgeCount = badgeCount
    }

    public var body: some View {
        HStack(spacing: 2) {
            ForEach(items) { item in
                let isSelected = selection == item
                Button {
                    guard selection != item else { return }
                    selection = item
                } label: {
                    HStack(spacing: 5) {
                        Text(label(item))
                            .anymorphText(
                                .callout,
                                weight: isSelected ? .emphasis : .base,
                                holdingWidthAt: .emphasis,
                                color: isSelected ? AnymorphColor.fgPrimary : AnymorphColor.fgQuaternary
                            )
                        if let c = badgeCount(item), c > 0 {
                            Text("\(c)")
                                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                                .fill(AnymorphColor.bgSurface)
                                .matchedGeometryEffect(id: "segment-plate", in: segmentNamespace)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .id(item)
            }
        }
        .animation(AnymorphMotion.fast, value: selection)
        .padding(3)
        .background(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous).fill(AnymorphColor.bgBase))
        .overlay(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous).strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
    }
}

// MARK: - 10. Avatar, Divider, Switch, TextField

/// A person's circular avatar: shows their synced profile image (e.g. Google Workspace photo)
/// when available and falls back cleanly to initials on the neutral surface.
public struct AnymorphAvatar: View {
    public let initials: String
    public let avatarURL: URL?
    public let size: CGFloat

    public init(initials: String, avatarURL: URL? = nil, size: CGFloat = 24) {
        self.initials = initials
        self.avatarURL = avatarURL
        self.size = size
    }

    public var body: some View {
        if let avatarURL {
            AsyncImage(url: avatarURL) { phase in
                switch phase {
                case .success(let image):
                    image
                        .resizable()
                        .scaledToFill()
                default:
                    fallbackInitials
                }
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(AnymorphColor.strokeBase, lineWidth: 0.5))
        } else {
            fallbackInitials
        }
    }

    private var fallbackInitials: some View {
        let fontSize: CGFloat = size <= 20 ? AnymorphFonts.minimumLegibleSize : (size <= 28 ? 11 : 13)
        return Text(initials.prefix(2).uppercased())
            .font(.system(size: fontSize, weight: .semibold))
            .foregroundStyle(AnymorphColor.fgSecondary)
            .frame(width: size, height: size)
            .background(Circle().fill(AnymorphColor.bgSurface))
    }
}

/// Leading avatar for a multi-account AI pool row: displays the account's synced profile photo
/// (with a small monochrome provider badge in the corner) when available, or the provider icon otherwise.
public struct MorphAccountAvatar: View {
    public let provider: String
    public let email: String
    public let avatarURL: URL?
    public let size: CGFloat

    public init(provider: String, email: String, avatarURL: URL?, size: CGFloat = 28) {
        self.provider = provider
        self.email = email
        self.avatarURL = avatarURL
        self.size = size
    }

    public var body: some View {
        if let avatarURL {
            ZStack(alignment: .bottomTrailing) {
                AnymorphAvatar(initials: accountInitials, avatarURL: avatarURL, size: size)
                providerCornerBadge
                    .offset(x: 3, y: 3)
            }
            .frame(width: size, height: size)
        } else if size == 28 {
            MorphEngine.icon(for: provider)
        } else {
            Group {
                if let brand = MorphBrand(provider: provider) {
                    MorphBrandMark(brand, size: max(12, round(size * 0.68)))
                } else {
                    Image(systemName: "cpu")
                        .font(.system(size: max(10, round(size * 0.48)), weight: .medium))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                }
            }
            .frame(width: size, height: size)
        }
    }

    private var accountInitials: String {
        let local = email.split(separator: "@").first.map(String.init) ?? email
        let trimmed = local.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "AI" : String(trimmed.prefix(2))
    }

    @ViewBuilder
    private var providerCornerBadge: some View {
        Group {
            if let brand = MorphBrand(provider: provider) {
                MorphBrandMark(brand, size: 8, color: AnymorphColor.fgPrimary)
            } else {
                Image(systemName: "cpu")
                    .font(.system(size: 7, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgPrimary)
            }
        }
        .frame(width: 14, height: 14)
        .background(Circle().fill(AnymorphColor.bgCard))
        .overlay(Circle().strokeBorder(AnymorphColor.bgGrouped, lineWidth: 1.5))
    }
}

public struct AnymorphDivider: View {
    public init() {}
    public var body: some View {
        Rectangle()
            .fill(AnymorphColor.strokeLight)
            .frame(height: 1)
    }
}

/// Antigravity-style shimmering status text ("Working", "Thinking · ...", live tool step):
/// a calm horizontal light sweep across muted monochrome ink, driven by Core Animation with zero per-frame
/// SwiftUI layout ticks and automatic pause when occluded, backgrounded, or parked offscreen.
public struct MorphShimmerText: View {
    public let text: String
    public let scale: AnymorphTypeScale
    public let weight: AnymorphFontWeight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.morphWindowVisibility) private var windowVisibility
    @Environment(\.morphTabPaneVisibility) private var tabPaneVisibility
    @Environment(\.morphMacCodeMediaVisibility) private var codeMediaVisibility

    public init(_ text: String, scale: AnymorphTypeScale = .body, weight: AnymorphFontWeight = .base) {
        self.text = text
        self.scale = scale
        self.weight = weight
    }

    public var body: some View {
        let shouldAnimate = MorphAnimationRenderPolicy.shouldAnimate(
            reduceMotion: reduceMotion,
            isAppBackground: scenePhase == .background,
            isWindowVisible: windowVisibility?.isVisible ?? true,
            isPaneVisible: tabPaneVisibility?.isVisible ?? true,
            isMediaVisible: codeMediaVisibility?.isVisible ?? true
        )
        let baseText = Text(text)
            .anymorphText(scale, weight: weight, color: AnymorphColor.fgTertiary)
            .lineLimit(1)
        if !shouldAnimate {
            baseText
        } else {
            baseText
                .overlay {
                    MorphShimmerSweepRepresentable(isActive: shouldAnimate)
                        .mask(
                            Text(text)
                                .anymorphText(scale, weight: weight, color: .white)
                                .lineLimit(1)
                        )
                        .allowsHitTesting(false)
                }
        }
    }
}

#if os(macOS)
struct MorphShimmerSweepRepresentable: NSViewRepresentable {
    var isActive: Bool = true
    var baseAlpha: CGFloat = 0
    var duration: CFTimeInterval = 1.8
    var bandRatio: CGFloat = 0.56
    var usesAlphaMask: Bool = false

    func makeNSView(context: Context) -> MorphMacShimmerSweepNSView {
        MorphMacShimmerSweepNSView(
            isActive: isActive,
            baseAlpha: baseAlpha,
            duration: duration,
            bandRatio: bandRatio,
            usesAlphaMask: usesAlphaMask
        )
    }

    func updateNSView(_ nsView: MorphMacShimmerSweepNSView, context: Context) {
        nsView.configure(
            isActive: isActive,
            baseAlpha: baseAlpha,
            duration: duration,
            bandRatio: bandRatio,
            usesAlphaMask: usesAlphaMask
        )
    }
}

/// Pure Core Animation shimmer sweep (`CAGradientLayer` + `CABasicAnimation`) with zero per-frame SwiftUI
/// layout ticks and `hitTest -> nil` so active live turns never churn `NSWindow.layoutIfNeeded`.
final class MorphMacShimmerSweepNSView: NSView {
    private static let sweepAnimationKey = "morph.shimmer.sweep"
    private let bandLayer = CAGradientLayer()
    private let highlightColor = NSColor(AnymorphColor.fgPrimary)
    private var animatedWidth: CGFloat = 0
    private var isActive: Bool
    private var baseAlpha: CGFloat
    private var duration: CFTimeInterval
    private var bandRatio: CGFloat
    private var usesAlphaMask: Bool

    override var isFlipped: Bool { true }

    init(
        isActive: Bool,
        baseAlpha: CGFloat,
        duration: CFTimeInterval,
        bandRatio: CGFloat,
        usesAlphaMask: Bool
    ) {
        self.isActive = isActive
        self.baseAlpha = baseAlpha
        self.duration = duration
        self.bandRatio = bandRatio
        self.usesAlphaMask = usesAlphaMask
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        bandLayer.startPoint = CGPoint(x: 0, y: 0.5)
        bandLayer.endPoint = CGPoint(x: 1, y: 0.5)
        bandLayer.locations = [0, 0.5, 1]
        layer?.addSublayer(bandLayer)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(
        isActive: Bool,
        baseAlpha: CGFloat,
        duration: CFTimeInterval,
        bandRatio: CGFloat,
        usesAlphaMask: Bool
    ) {
        let colorChanged = self.baseAlpha != baseAlpha || self.usesAlphaMask != usesAlphaMask
        let motionChanged = self.isActive != isActive || self.duration != duration || self.bandRatio != bandRatio
        self.isActive = isActive
        self.baseAlpha = baseAlpha
        self.duration = duration
        self.bandRatio = bandRatio
        self.usesAlphaMask = usesAlphaMask
        if colorChanged {
            updateColors()
        }
        if motionChanged {
            animatedWidth = 0
            syncAnimation()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncAnimation()
    }

    override func layout() {
        super.layout()
        syncAnimation()
    }

    private func updateColors() {
        let resolved: CGColor
        if usesAlphaMask {
            resolved = NSColor.white.cgColor
        } else {
            var color = highlightColor.cgColor
            effectiveAppearance.performAsCurrentDrawingAppearance {
                color = highlightColor.cgColor
            }
            resolved = color
        }
        let clear = resolved.copy(alpha: 0) ?? NSColor.clear.cgColor
        let backdrop = baseAlpha > 0 ? (resolved.copy(alpha: baseAlpha) ?? clear) : nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = backdrop
        bandLayer.colors = [clear, resolved, clear]
        CATransaction.commit()
    }

    private func syncAnimation() {
        guard isActive, window != nil, bounds.width > 0, bounds.height > 0 else {
            bandLayer.removeAnimation(forKey: Self.sweepAnimationKey)
            bandLayer.isHidden = true
            animatedWidth = 0
            return
        }
        let width = max(bounds.width, 40)
        let height = max(bounds.height, 1)
        let bandWidth = max(width * bandRatio, 36)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bandLayer.isHidden = false
        bandLayer.frame = CGRect(x: 0, y: 0, width: bandWidth, height: height)
        CATransaction.commit()

        guard abs(animatedWidth - width) > 0.5 || bandLayer.animation(forKey: Self.sweepAnimationKey) == nil else {
            return
        }
        animatedWidth = width
        let animation = CABasicAnimation(keyPath: "transform.translation.x")
        animation.fromValue = -bandWidth * 1.25
        animation.toValue = width + bandWidth * 0.25
        animation.duration = duration
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        bandLayer.add(animation, forKey: Self.sweepAnimationKey)
    }
}
#else
struct MorphShimmerSweepRepresentable: UIViewRepresentable {
    var isActive: Bool = true
    var baseAlpha: CGFloat = 0
    var duration: CFTimeInterval = 1.8
    var bandRatio: CGFloat = 0.56
    var usesAlphaMask: Bool = false

    func makeUIView(context: Context) -> MorphIOSShimmerSweepUIView {
        MorphIOSShimmerSweepUIView(
            isActive: isActive,
            baseAlpha: baseAlpha,
            duration: duration,
            bandRatio: bandRatio,
            usesAlphaMask: usesAlphaMask
        )
    }

    func updateUIView(_ uiView: MorphIOSShimmerSweepUIView, context: Context) {
        uiView.configure(
            isActive: isActive,
            baseAlpha: baseAlpha,
            duration: duration,
            bandRatio: bandRatio,
            usesAlphaMask: usesAlphaMask
        )
    }
}

/// Pure Core Animation shimmer sweep on iOS matching macOS (0% main-thread SwiftUI layout ticks).
final class MorphIOSShimmerSweepUIView: UIView {
    private static let sweepAnimationKey = "morph.shimmer.sweep"
    private let bandLayer = CAGradientLayer()
    private let highlightColor = UIColor(AnymorphColor.fgPrimary)
    private var animatedWidth: CGFloat = 0
    private var isActive: Bool
    private var baseAlpha: CGFloat
    private var duration: CFTimeInterval
    private var bandRatio: CGFloat
    private var usesAlphaMask: Bool

    init(
        isActive: Bool,
        baseAlpha: CGFloat,
        duration: CFTimeInterval,
        bandRatio: CGFloat,
        usesAlphaMask: Bool
    ) {
        self.isActive = isActive
        self.baseAlpha = baseAlpha
        self.duration = duration
        self.bandRatio = bandRatio
        self.usesAlphaMask = usesAlphaMask
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        layer.masksToBounds = true
        bandLayer.startPoint = CGPoint(x: 0, y: 0.5)
        bandLayer.endPoint = CGPoint(x: 1, y: 0.5)
        bandLayer.locations = [0, 0.5, 1]
        layer.addSublayer(bandLayer)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: MorphIOSShimmerSweepUIView, _) in
            self.updateColors()
        }
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        isActive: Bool,
        baseAlpha: CGFloat,
        duration: CFTimeInterval,
        bandRatio: CGFloat,
        usesAlphaMask: Bool
    ) {
        let colorChanged = self.baseAlpha != baseAlpha || self.usesAlphaMask != usesAlphaMask
        let motionChanged = self.isActive != isActive || self.duration != duration || self.bandRatio != bandRatio
        self.isActive = isActive
        self.baseAlpha = baseAlpha
        self.duration = duration
        self.bandRatio = bandRatio
        self.usesAlphaMask = usesAlphaMask
        if colorChanged {
            updateColors()
        }
        if motionChanged {
            animatedWidth = 0
            syncAnimation()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncAnimation()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncAnimation()
    }

    private func updateColors() {
        let resolved: CGColor = usesAlphaMask
            ? UIColor.white.cgColor
            : highlightColor.resolvedColor(with: traitCollection).cgColor
        let clear = resolved.copy(alpha: 0) ?? UIColor.clear.cgColor
        let backdrop = baseAlpha > 0 ? (resolved.copy(alpha: baseAlpha) ?? clear) : nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = backdrop
        bandLayer.colors = [clear, resolved, clear]
        CATransaction.commit()
    }

    private func syncAnimation() {
        guard isActive, window != nil, bounds.width > 0, bounds.height > 0 else {
            bandLayer.removeAnimation(forKey: Self.sweepAnimationKey)
            bandLayer.isHidden = true
            animatedWidth = 0
            return
        }
        let width = max(bounds.width, 40)
        let height = max(bounds.height, 1)
        let bandWidth = max(width * bandRatio, 36)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bandLayer.isHidden = false
        bandLayer.frame = CGRect(x: 0, y: 0, width: bandWidth, height: height)
        CATransaction.commit()

        guard abs(animatedWidth - width) > 0.5 || bandLayer.animation(forKey: Self.sweepAnimationKey) == nil else {
            return
        }
        animatedWidth = width
        let animation = CABasicAnimation(keyPath: "transform.translation.x")
        animation.fromValue = -bandWidth * 1.25
        animation.toValue = width + bandWidth * 0.25
        animation.duration = duration
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        bandLayer.add(animation, forKey: Self.sweepAnimationKey)
    }
}
#endif

/// Quiet monochrome rotating sync icon for remote thread and workspace syncing.
/// Uses native SF Symbol rotation so idle layout stays at 0% CPU and pauses when occluded, backgrounded, or parked.
public struct MorphSyncIcon: View {
    public let size: CGFloat
    public let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.morphWindowVisibility) private var windowVisibility
    @Environment(\.morphTabPaneVisibility) private var tabPaneVisibility
    @Environment(\.morphMacCodeMediaVisibility) private var codeMediaVisibility

    public init(size: CGFloat = 12, color: Color = AnymorphColor.fgSecondary) {
        self.size = size
        self.color = color
    }

    public var body: some View {
        let shouldAnimate = MorphAnimationRenderPolicy.shouldAnimate(
            reduceMotion: reduceMotion,
            isAppBackground: scenePhase == .background,
            isWindowVisible: windowVisibility?.isVisible ?? true,
            isPaneVisible: tabPaneVisibility?.isVisible ?? true,
            isMediaVisible: codeMediaVisibility?.isVisible ?? true
        )
        Image(systemName: "arrow.triangle.2.circlepath")
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(color)
            .symbolEffect(.rotate.byLayer, options: .repeat(.continuous), isActive: shouldAnimate)
    }
}

/// Antigravity-style 2×2 animated dot matrix shown on running sidebar threads and active tool groups.
/// Uses native Core Animation `CALayer` keyframe animations on the GPU render server so active spinners incur
/// 0% main-thread SwiftUI layout/constraint churn and pause automatically when hidden, occluded, or parked.
public struct MorphAntigravityDots: View, Equatable {
    public let dotSize: CGFloat
    public let spacing: CGFloat
    public let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.morphWindowVisibility) private var windowVisibility
    @Environment(\.morphTabPaneVisibility) private var tabPaneVisibility
    @Environment(\.morphMacCodeMediaVisibility) private var codeMediaVisibility

    public init(dotSize: CGFloat = 2.6, spacing: CGFloat = 2.4, color: Color = AnymorphColor.fgPrimary) {
        self.dotSize = dotSize
        self.spacing = spacing
        self.color = color
    }

    public nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.dotSize == rhs.dotSize && lhs.spacing == rhs.spacing && lhs.color == rhs.color
    }

    public var body: some View {
        let side = dotSize * 2 + spacing
        let shouldAnimate = MorphAnimationRenderPolicy.shouldAnimate(
            reduceMotion: reduceMotion,
            isAppBackground: scenePhase == .background,
            isWindowVisible: windowVisibility?.isVisible ?? true,
            isPaneVisible: tabPaneVisibility?.isVisible ?? true,
            isMediaVisible: codeMediaVisibility?.isVisible ?? true
        )
        MorphAntigravityDotsLayerRepresentable(
            dotSize: dotSize,
            spacing: spacing,
            color: color,
            isActive: shouldAnimate
        )
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

#if os(macOS)
private struct MorphAntigravityDotsLayerRepresentable: NSViewRepresentable {
    let dotSize: CGFloat
    let spacing: CGFloat
    let color: Color
    let isActive: Bool

    func makeNSView(context: Context) -> MorphAntigravityDotsNSView {
        MorphAntigravityDotsNSView(dotSize: dotSize, spacing: spacing, nsColor: NSColor(color), isActive: isActive)
    }

    func updateNSView(_ nsView: MorphAntigravityDotsNSView, context: Context) {
        nsView.configure(dotSize: dotSize, spacing: spacing, nsColor: NSColor(color), isActive: isActive)
    }
}

private final class MorphAntigravityDotsNSView: NSView {
    private let dotLayers: [CALayer] = (0..<4).map { _ in CALayer() }
    private var dotSize: CGFloat
    private var spacing: CGFloat
    private var nsColor: NSColor
    private var isActive: Bool
    private var isAnimating = false

    // Shared clockwise wave values (0.28 ... 1.0 ... 0.28) sampled over one 1.5s cycle.
    private static let opacityValues: [NSNumber] = (0...12).map { step in
        let angle = (Double(step) / 12.0) * 2.0 * .pi
        let wave = (sin(angle) + 1.0) * 0.5
        return NSNumber(value: 0.28 + 0.72 * wave)
    }
    private static let keyTimes: [NSNumber] = (0...12).map { NSNumber(value: Double($0) / 12.0) }
    /// Clockwise ripple order across [top-left, top-right, bottom-left, bottom-right].
    private static let phaseOffsets: [CFTimeInterval] = [0.0, 0.375, 1.125, 0.75]
    private static let staticOpacities: [Float] = [0.95, 0.55, 0.55, 0.95]

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(dotSize: CGFloat, spacing: CGFloat, nsColor: NSColor, isActive: Bool) {
        self.dotSize = dotSize
        self.spacing = spacing
        self.nsColor = nsColor
        self.isActive = isActive
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        for dot in dotLayers {
            layer?.addSublayer(dot)
        }
        updateGeometryAndColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(dotSize: CGFloat, spacing: CGFloat, nsColor: NSColor, isActive: Bool) {
        let geometryChanged = self.dotSize != dotSize || self.spacing != spacing
        let colorChanged = self.nsColor != nsColor
        let motionChanged = self.isActive != isActive
        self.dotSize = dotSize
        self.spacing = spacing
        self.nsColor = nsColor
        self.isActive = isActive
        if geometryChanged || colorChanged {
            updateGeometryAndColors()
        }
        if motionChanged {
            syncAnimationState()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncAnimationState()
    }

    override func layout() {
        super.layout()
        updateGeometry()
    }

    private func updateGeometryAndColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateGeometry()
        updateColorsLocked()
        CATransaction.commit()
    }

    private func updateGeometry() {
        let step = dotSize + spacing
        let origins: [(CGFloat, CGFloat)] = [
            (0, 0),
            (step, 0),
            (0, step),
            (step, step),
        ]
        let radius = dotSize * 0.5
        for (idx, dot) in dotLayers.enumerated() {
            let o = origins[idx]
            dot.frame = CGRect(x: o.0, y: o.1, width: dotSize, height: dotSize)
            dot.cornerRadius = radius
        }
    }

    private func updateColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateColorsLocked()
        CATransaction.commit()
    }

    private func updateColorsLocked() {
        var resolved: CGColor = nsColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = nsColor.cgColor
        }
        for dot in dotLayers {
            dot.backgroundColor = resolved
        }
    }

    private func syncAnimationState() {
        let shouldAnimate = window != nil && isActive
        if shouldAnimate {
            guard !isAnimating else { return }
            isAnimating = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (idx, dot) in dotLayers.enumerated() {
                dot.opacity = 1.0
                let anim = CAKeyframeAnimation(keyPath: "opacity")
                anim.values = Self.opacityValues
                anim.keyTimes = Self.keyTimes
                anim.duration = 1.5
                anim.repeatCount = .infinity
                anim.timeOffset = Self.phaseOffsets[idx]
                anim.isRemovedOnCompletion = false
                dot.add(anim, forKey: "morph.ripple")
            }
            CATransaction.commit()
        } else {
            isAnimating = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (idx, dot) in dotLayers.enumerated() {
                dot.removeAnimation(forKey: "morph.ripple")
                dot.opacity = Self.staticOpacities[idx]
            }
            CATransaction.commit()
        }
    }
}
#else
private struct MorphAntigravityDotsLayerRepresentable: UIViewRepresentable {
    let dotSize: CGFloat
    let spacing: CGFloat
    let color: Color
    let isActive: Bool

    func makeUIView(context: Context) -> MorphAntigravityDotsUIView {
        MorphAntigravityDotsUIView(dotSize: dotSize, spacing: spacing, uiColor: UIColor(color), isActive: isActive)
    }

    func updateUIView(_ uiView: MorphAntigravityDotsUIView, context: Context) {
        uiView.configure(dotSize: dotSize, spacing: spacing, uiColor: UIColor(color), isActive: isActive)
    }
}

private final class MorphAntigravityDotsUIView: UIView {
    private let dotLayers: [CALayer] = (0..<4).map { _ in CALayer() }
    private var dotSize: CGFloat
    private var spacing: CGFloat
    private var uiColor: UIColor
    private var isActive: Bool
    private var isAnimating = false

    private static let opacityValues: [NSNumber] = (0...12).map { step in
        let angle = (Double(step) / 12.0) * 2.0 * .pi
        let wave = (sin(angle) + 1.0) * 0.5
        return NSNumber(value: 0.28 + 0.72 * wave)
    }
    private static let keyTimes: [NSNumber] = (0...12).map { NSNumber(value: Double($0) / 12.0) }
    private static let phaseOffsets: [CFTimeInterval] = [0.0, 0.375, 1.125, 0.75]
    private static let staticOpacities: [Float] = [0.95, 0.55, 0.55, 0.95]

    init(dotSize: CGFloat, spacing: CGFloat, uiColor: UIColor, isActive: Bool) {
        self.dotSize = dotSize
        self.spacing = spacing
        self.uiColor = uiColor
        self.isActive = isActive
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        for dot in dotLayers {
            layer.addSublayer(dot)
        }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: MorphAntigravityDotsUIView, _) in
            self.updateColors()
        }
        updateGeometryAndColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(dotSize: CGFloat, spacing: CGFloat, uiColor: UIColor, isActive: Bool) {
        let geometryChanged = self.dotSize != dotSize || self.spacing != spacing
        let colorChanged = self.uiColor != uiColor
        let motionChanged = self.isActive != isActive
        self.dotSize = dotSize
        self.spacing = spacing
        self.uiColor = uiColor
        self.isActive = isActive
        if geometryChanged || colorChanged {
            updateGeometryAndColors()
        }
        if motionChanged {
            syncAnimationState()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncAnimationState()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateGeometry()
    }

    private func updateGeometryAndColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateGeometry()
        updateColorsLocked()
        CATransaction.commit()
    }

    private func updateGeometry() {
        let step = dotSize + spacing
        let origins: [(CGFloat, CGFloat)] = [
            (0, 0),
            (step, 0),
            (0, step),
            (step, step),
        ]
        let radius = dotSize * 0.5
        for (idx, dot) in dotLayers.enumerated() {
            let o = origins[idx]
            dot.frame = CGRect(x: o.0, y: o.1, width: dotSize, height: dotSize)
            dot.cornerRadius = radius
        }
    }

    private func updateColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateColorsLocked()
        CATransaction.commit()
    }

    private func updateColorsLocked() {
        let resolved = uiColor.resolvedColor(with: traitCollection).cgColor
        for dot in dotLayers {
            dot.backgroundColor = resolved
        }
    }

    private func syncAnimationState() {
        let shouldAnimate = window != nil && isActive
        if shouldAnimate {
            guard !isAnimating else { return }
            isAnimating = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (idx, dot) in dotLayers.enumerated() {
                dot.opacity = 1.0
                let anim = CAKeyframeAnimation(keyPath: "opacity")
                anim.values = Self.opacityValues
                anim.keyTimes = Self.keyTimes
                anim.duration = 1.5
                anim.repeatCount = .infinity
                anim.timeOffset = Self.phaseOffsets[idx]
                anim.isRemovedOnCompletion = false
                dot.add(anim, forKey: "morph.ripple")
            }
            CATransaction.commit()
        } else {
            isAnimating = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (idx, dot) in dotLayers.enumerated() {
                dot.removeAnimation(forKey: "morph.ripple")
                dot.opacity = Self.staticOpacities[idx]
            }
            CATransaction.commit()
        }
    }
}
#endif

/// Semantic status dot for Morph Code sidebar rows, folder headers, and mode switcher indicators.
public struct MorphCodeStatusDot: View {
    public let status: CodeThreadVisualStatus
    public var size: CGFloat

    public init(_ status: CodeThreadVisualStatus, size: CGFloat = 7) {
        self.status = status
        self.size = size
    }

    public var body: some View {
        if let color = AnymorphColor.codeStatus(status) {
            Circle()
                .fill(color)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}

/// Exact Lucide-geometry vector icons matching Antigravity's action bar iconography
/// (24×24 coordinate space, rounded caps/joins, uniform light-regular stroke).
public enum MorphLucideKind: Sendable {
    case copy
    case check
    case pencil
    case undo
    case redo
    case x
    case arrowUp
    case arrowDown
    case cornerDownRight
    case gitBranch
    case folder
    case folderOpen
}

public struct MorphLucideIcon: View {
    public let kind: MorphLucideKind
    public let size: CGFloat
    /// Optional stroke width in Lucide's canonical 24×24 viewBox units. When nil, resolves from `MorphChromeStyle`.
    public let strokeWidth: CGFloat?
    public let fillOpacity: Double
    @Environment(\.colorScheme) private var colorScheme

    public init(_ kind: MorphLucideKind, size: CGFloat = 14, strokeWidth: CGFloat? = nil, fillOpacity: Double = 0) {
        self.kind = kind
        self.size = size
        self.strokeWidth = strokeWidth
        self.fillOpacity = fillOpacity
    }

    public var body: some View {
        let spec = MorphChromeStyle.resolved(isDark: colorScheme == .dark).lucideIcon
        let resolvedLineWidth = CGFloat(
            spec.resolvedLineWidth(
                forSize: Double(size),
                strokeWidthOverride: strokeWidth.map(Double.init)
            )
        )
        ZStack {
            if fillOpacity > 0 {
                MorphLucideShape(kind: kind)
                    .fill()
                    .opacity(fillOpacity)
            }
            MorphLucideShape(kind: kind)
                .stroke(style: StrokeStyle(lineWidth: resolvedLineWidth, lineCap: .round, lineJoin: .round))
        }
        .frame(width: size, height: size)
    }
}

private struct MorphLucideShape: Shape {
    let kind: MorphLucideKind

    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24.0
        let sy = rect.height / 24.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var p = Path()
        /// A radius-2 rounded corner at (cx, cy) turning toward (nx, ny), as Lucide's `a2 2` arcs draw it.
        func corner(_ cx: CGFloat, _ cy: CGFloat, _ nx: CGFloat, _ ny: CGFloat) {
            p.addArc(tangent1End: pt(cx, cy), tangent2End: pt(nx, ny), radius: 2 * min(sx, sy))
        }
        switch kind {
        case .copy:
            // Lucide `copy`: front rounded square (8,8,14,14,r=2) + back L-frame
            p.addRoundedRect(
                in: CGRect(x: rect.minX + 8 * sx, y: rect.minY + 8 * sy, width: 14 * sx, height: 14 * sy),
                cornerSize: CGSize(width: 2.2 * sx, height: 2.2 * sy)
            )
            p.move(to: pt(4, 16))
            p.addQuadCurve(to: pt(2, 14), control: pt(2, 16))
            p.addLine(to: pt(2, 4))
            p.addQuadCurve(to: pt(4, 2), control: pt(2, 2))
            p.addLine(to: pt(14, 2))
            p.addQuadCurve(to: pt(16, 4), control: pt(16, 2))
        case .check:
            p.move(to: pt(20, 6))
            p.addLine(to: pt(9, 17))
            p.addLine(to: pt(4, 12))
        case .pencil:
            // Lucide `pencil`
            p.move(to: pt(17.5, 3.5))
            p.addQuadCurve(to: pt(20.5, 3.5), control: pt(19, 2))
            p.addQuadCurve(to: pt(20.5, 6.5), control: pt(22, 5))
            p.addLine(to: pt(7.5, 19.5))
            p.addLine(to: pt(2.5, 21.5))
            p.addLine(to: pt(4.5, 16.5))
            p.closeSubpath()
            p.move(to: pt(15, 6))
            p.addLine(to: pt(18, 9))
        case .undo:
            // Lucide `undo-2`
            p.move(to: pt(9, 14))
            p.addLine(to: pt(4, 9))
            p.addLine(to: pt(9, 4))
            p.move(to: pt(4, 9))
            p.addLine(to: pt(14.5, 9))
            p.addArc(center: pt(14.5, 14.5), radius: 5.5 * sx, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
            p.addLine(to: pt(11, 20))
        case .redo:
            // Lucide `redo-2`
            p.move(to: pt(15, 14))
            p.addLine(to: pt(20, 9))
            p.addLine(to: pt(15, 4))
            p.move(to: pt(20, 9))
            p.addLine(to: pt(9.5, 9))
            p.addArc(center: pt(9.5, 14.5), radius: 5.5 * sx, startAngle: .degrees(-90), endAngle: .degrees(-270), clockwise: true)
            p.addLine(to: pt(13, 20))
        case .x:
            p.move(to: pt(18, 6))
            p.addLine(to: pt(6, 18))
            p.move(to: pt(6, 6))
            p.addLine(to: pt(18, 18))
        case .arrowUp:
            p.move(to: pt(12, 19))
            p.addLine(to: pt(12, 5))
            p.move(to: pt(5, 12))
            p.addLine(to: pt(12, 5))
            p.addLine(to: pt(19, 12))
        case .arrowDown:
            p.move(to: pt(12, 5))
            p.addLine(to: pt(12, 19))
            p.move(to: pt(19, 12))
            p.addLine(to: pt(12, 19))
            p.addLine(to: pt(5, 12))
        case .cornerDownRight:
            p.move(to: pt(15, 10))
            p.addLine(to: pt(20, 15))
            p.addLine(to: pt(15, 20))
            p.move(to: pt(4, 4))
            p.addLine(to: pt(4, 11))
            p.addQuadCurve(to: pt(8, 15), control: pt(4, 15))
            p.addLine(to: pt(20, 15))
        case .gitBranch:
            // Lucide `git-branch`
            p.move(to: pt(6, 3))
            p.addLine(to: pt(6, 15))
            p.addEllipse(in: CGRect(x: 15 * sx, y: 3 * sy, width: 6 * sx, height: 6 * sy))
            p.addEllipse(in: CGRect(x: 3 * sx, y: 15 * sy, width: 6 * sx, height: 6 * sy))
            p.move(to: pt(18, 9))
            p.addCurve(to: pt(9, 18), control1: pt(18, 14), control2: pt(14, 18))
        case .folder:
            // Lucide `folder`: radius-2 corners, the tab's slanted edge filleted into the top lines.
            p.move(to: pt(20, 20))
            corner(22, 20, 22, 18)
            corner(22, 6, 20, 6)
            corner(11.02, 6, 9.6, 3.9)
            corner(8.99, 3, 4, 3)
            corner(2, 3, 2, 5)
            corner(2, 20, 4, 20)
            p.closeSubpath()
        case .folderOpen:
            // Lucide `folder-open`: the back panel and the front flap tipped forward.
            p.move(to: pt(6, 14))
            corner(8.07, 10, 20, 10)
            corner(22.58, 10, 20.4, 18.5)
            corner(20.02, 20, 4, 20)
            corner(2, 20, 2, 18)
            corner(2, 3, 4, 3)
            corner(8.98, 3, 10.4, 5.1)
            corner(11.01, 6, 18, 6)
            corner(20, 6, 20, 8)
            p.addLine(to: pt(20, 10))
        }
        return p
    }
}

/// Switch (switch.tsx): a 36×20 track, inverse when on and disabled-gray when off, under a 16pt knob.
/// Give the Toggle an accessibility label; the style draws the switch alone.
public struct AnymorphSwitchStyle: ToggleStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        AnymorphSwitch(configuration: configuration)
    }

    private struct AnymorphSwitch: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            let on = configuration.isOn
            ZStack(alignment: on ? .trailing : .leading) {
                Capsule().fill(on ? AnymorphColor.bgInverse : AnymorphColor.bgDisabled)
                Circle()
                    .fill(on ? AnymorphColor.bgBase : Color.white)
                    .frame(width: 16, height: 16)
                    .shadow(color: Color.black.opacity(0.15), radius: 1, x: 0, y: 1)
                    .padding(2)
            }
            .frame(width: 36, height: 20)
            .opacity(isEnabled ? 1 : 0.5)
            .contentShape(Capsule())
            .morphPointerCursor()
            .onTapGesture {
                guard isEnabled else { return }
                withAnimation(AnymorphMotion.fast) { configuration.isOn.toggle() }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isToggle)
            .accessibilityValue(on ? L("On__v2") : L("Off__v2"))
            .accessibilityAction { configuration.isOn.toggle() }
        }
    }
}

/// A number with a minus and a plus button, the in-app stand-in for the system `Stepper`. Steps clamp to the range, and
/// VoiceOver can adjust it with swipe up and down.
public struct AnymorphStepper: View {
    let label: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    let step: Int

    public init(_ label: String, value: Binding<Int>, in range: ClosedRange<Int>, step: Int = 1) {
        self.label = label
        self._value = value
        self.range = range
        self.step = step
    }

    public var body: some View {
        HStack(spacing: 10) {
            Text(label)
                .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary, tabular: true)
            HStack(spacing: 4) {
                button("minus", delta: -step, name: L("Decrease"))
                button("plus", delta: step, name: L("Increase"))
            }
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = min(value + step, range.upperBound)
            case .decrement: value = max(value - step, range.lowerBound)
            @unknown default: break
            }
        }
    }

    private func button(_ symbol: String, delta: Int, name: String) -> some View {
        let next = min(max(value + delta, range.lowerBound), range.upperBound)
        let canStep = next != value
        return Button {
            value = next
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(canStep ? AnymorphColor.fgSecondary : AnymorphColor.fgDisabled)
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous).fill(AnymorphColor.bgSurface))
                .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous))
        }
        .buttonStyle(MorphStepperPressStyle())
        .disabled(!canStep)
    }
}

private struct MorphStepperPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .animation(AnymorphMotion.fast, value: configuration.isPressed)
            .morphPointerCursor()
    }
}

public enum AnymorphFieldAppearance {
    /// Input: base fill with a base hairline that turns strong while typing.
    case outlined
    /// SearchBar: subtle fill without a border at rest; the border appears while typing.
    case filled
    /// Sidebar SearchBar: tuned for the translucent high-key light sidebar and black dark sidebar.
    case sidebarFilled
}

public struct AnymorphTextField: View {
    public let placeholder: String
    @Binding public var text: String
    public var leadingSystemImage: String?
    public var appearance: AnymorphFieldAppearance
    public var isSecure: Bool
    public var focusOnAppear: Bool
    public var onSubmit: (() -> Void)?
    @FocusState private var focused: Bool

    public init(
        _ placeholder: String,
        text: Binding<String>,
        leadingSystemImage: String? = nil,
        appearance: AnymorphFieldAppearance = .outlined,
        isSecure: Bool = false,
        focusOnAppear: Bool = false,
        onSubmit: (() -> Void)? = nil
    ) {
        self.placeholder = placeholder
        self._text = text
        self.leadingSystemImage = leadingSystemImage
        self.appearance = appearance
        self.isSecure = isSecure
        self.focusOnAppear = focusOnAppear
        self.onSubmit = onSubmit
    }

    private var fill: Color {
        guard !focused else { return AnymorphColor.bgBase }
        switch appearance {
        case .outlined: return AnymorphColor.bgBase
        case .filled: return AnymorphColor.bgSubtle
        case .sidebarFilled: return AnymorphColor.sidebarSearchFill
        }
    }

    private var border: Color {
        switch appearance {
        case .outlined: return focused ? AnymorphColor.strokeStrong : AnymorphColor.strokeBase
        case .filled, .sidebarFilled: return focused ? AnymorphColor.strokeBase : .clear
        }
    }

    public var body: some View {
        HStack(spacing: 8) {
            if let leadingSystemImage {
                Image(systemName: leadingSystemImage)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(AnymorphColor.fgSecondary)
            }
            Group {
                if isSecure {
                    SecureField(placeholder, text: $text)
                } else {
                    TextField(placeholder, text: $text)
                }
            }
            .textFieldStyle(.plain)
            .font(AnymorphFonts.font(.callout, weight: .base))
            .foregroundStyle(AnymorphColor.fgPrimary)
            .focused($focused)
            .onSubmit { onSubmit?() }
        }
        .padding(.horizontal, appearance == .filled ? 10 : 12)
        .frame(height: 32)
        .background(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous).fill(fill))
        .overlay(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous).strokeBorder(border, lineWidth: 1))
        .morphMacFocusPreserveRegion()
        .animation(AnymorphMotion.fast, value: focused)
        .onAppear {
            guard focusOnAppear else { return }
            Task { @MainActor in focused = true }
        }
    }
}

// MARK: - 11. Assistant Chat Components (assistant mark, composer, steps, markdown, toast)

/// The assistant's figure: the logo's three diamonds swollen into soft, gummy shapes, with two small eyes cut out of
/// the top one. Like Pickle and Dots it gives the assistant a face without turning it into a drawn character, and it
/// keeps the logo's layout. The app icon and menu bar keep the official sharp mark (`AnymorphLogoMark`).
enum MorphAssistantFigure {
    /// Centers of the left, top and right diamonds in `anymorph_logo.svg` units.
    private static let centers = [
        CGPoint(x: 6.1211, y: 13.5),
        CGPoint(x: 13.499, y: 6.1221),
        CGPoint(x: 20.8779, y: 13.5),
    ]
    /// The logo's diamond side grown by 10%, so the rounded shapes keep the logo's weight. The gaps stay open.
    private static let side: CGFloat = 12.2422 / 2.0.squareRoot() * 1.10

    /// One rounded diamond around `center`, in logo units.
    private static func shape(at center: CGPoint) -> Path {
        Path(
            roundedRect: CGRect(x: -side / 2, y: -side / 2, width: side, height: side),
            cornerRadius: side * 0.42,
            style: .continuous
        )
        .applying(CGAffineTransform(rotationAngle: .pi / 4))
        .applying(CGAffineTransform(translationX: center.x, y: center.y))
    }

    /// The three shapes' bounds in logo units.
    private static let bounds = centers.reduce(CGRect.null) { $0.union(shape(at: $1).boundingRect) }

    /// Height over width, about 0.70.
    static let aspectRatio = bounds.height / bounds.width

    /// The left, top and right shapes scaled into `size`. The top shape carries the eyes as holes, so fill each path
    /// with `FillStyle(eoFill: true)`; whatever is behind the figure shows through them.
    static func paths(in size: CGSize) -> [Path] {
        let scale = size.width / bounds.width
        let fit = CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
        var shapes = centers.map { shape(at: $0).applying(fit) }
        // Two upright capsules on the top shape. Below about 28pt they keep a minimum size, so the face still
        // reads at the 22–24pt header and settings sizes.
        let topSide = side * scale
        let eye = CGSize(width: max(topSide * 0.12, 1.25), height: max(topSide * 0.22, 2.2))
        let spread = max(topSide * 0.17, 1.45)
        let face = centers[1].applying(fit)
        for direction in [-1.0, 1.0] {
            let eyeRect = CGRect(
                x: face.x + direction * spread - eye.width / 2,
                y: face.y + topSide * 0.02 - eye.height / 2,
                width: eye.width,
                height: eye.height
            )
            shapes[1].addPath(Path(roundedRect: eyeRect, cornerRadius: eye.width / 2))
        }
        return shapes
    }
}

/// The assistant's avatar: `MorphAssistantFigure` in ink with no circle or tile behind it, the way Grok Bot draws a
/// bot as a bare figure. Primary ink by default (black in light mode, white in dark mode), dimmed by callers such as a
/// tab at rest; the shapes pulse while the assistant works.
public struct MorphAssistantMark: View {
    /// The figure's width. The height follows its proportions (`MorphAssistantFigure.aspectRatio`).
    public let width: CGFloat
    public var isWorking: Bool
    public var color: Color

    public init(width: CGFloat = 20, isWorking: Bool = false, color: Color = AnymorphColor.fgPrimary) {
        self.width = width
        self.isWorking = isWorking
        self.color = color
    }

    public var body: some View {
        if isWorking {
            MorphThinkingMark(width: width, color: color)
        } else {
            Canvas { ctx, size in
                for path in MorphAssistantFigure.paths(in: size) {
                    ctx.fill(path, with: .color(color), style: FillStyle(eoFill: true))
                }
            }
            .frame(width: width, height: width * MorphAssistantFigure.aspectRatio)
            // The assistant's name always sits next to the figure, so VoiceOver reads the name alone.
            .accessibilityHidden(true)
        }
    }
}

/// The assistant's figure with its three shapes pulsing in turn via Core Animation `CAShapeLayer`s
/// (zero SwiftUI `.repeatForever` / `TimelineView` ticks; pauses automatically when hidden, occluded, or parked).
public struct MorphThinkingMark: View {
    public var width: CGFloat
    public var color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.morphWindowVisibility) private var windowVisibility
    @Environment(\.morphTabPaneVisibility) private var tabPaneVisibility
    @Environment(\.morphMacCodeMediaVisibility) private var codeMediaVisibility

    public init(width: CGFloat = 16, color: Color = AnymorphColor.fgTertiary) {
        self.width = width
        self.color = color
    }

    public var body: some View {
        let shouldAnimate = MorphAnimationRenderPolicy.shouldAnimate(
            reduceMotion: reduceMotion,
            isAppBackground: scenePhase == .background,
            isWindowVisible: windowVisibility?.isVisible ?? true,
            isPaneVisible: tabPaneVisibility?.isVisible ?? true,
            isMediaVisible: codeMediaVisibility?.isVisible ?? true
        )
        MorphThinkingMarkLayerRepresentable(
            color: color,
            isActive: shouldAnimate
        )
        .frame(width: width, height: width * MorphAssistantFigure.aspectRatio)
        .accessibilityLabel(L("Working.."))
    }
}

#if os(macOS)
private struct MorphThinkingMarkLayerRepresentable: NSViewRepresentable {
    let color: Color
    let isActive: Bool

    func makeNSView(context: Context) -> MorphThinkingMarkNSView {
        MorphThinkingMarkNSView(nsColor: NSColor(color), isActive: isActive)
    }

    func updateNSView(_ nsView: MorphThinkingMarkNSView, context: Context) {
        nsView.configure(nsColor: NSColor(color), isActive: isActive)
    }
}

private final class MorphThinkingMarkNSView: NSView {
    private let pieceLayers: [CAShapeLayer] = (0..<3).map { _ in
        let layer = CAShapeLayer()
        layer.fillRule = .evenOdd
        return layer
    }
    private var nsColor: NSColor
    private var isActive: Bool
    private var isAnimating = false
    private var lastSize: CGSize = .zero

    private static let opacityValues: [NSNumber] = (0...12).map { step in
        let angle = (Double(step) / 12.0) * 2.0 * .pi
        let wave = (1.0 - cos(angle)) * 0.5
        return NSNumber(value: 0.25 + 0.75 * wave)
    }
    private static let keyTimes: [NSNumber] = (0...12).map { NSNumber(value: Double($0) / 12.0) }
    private static let phaseOffsets: [CFTimeInterval] = [0.0, 0.22, 0.44]
    private static let staticOpacities: [Float] = [0.55, 0.95, 0.55]

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(nsColor: NSColor, isActive: Bool) {
        self.nsColor = nsColor
        self.isActive = isActive
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        for (idx, piece) in pieceLayers.enumerated() {
            piece.opacity = Self.staticOpacities[idx]
            layer?.addSublayer(piece)
        }
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(nsColor: NSColor, isActive: Bool) {
        let colorChanged = self.nsColor != nsColor
        let motionChanged = self.isActive != isActive
        self.nsColor = nsColor
        self.isActive = isActive
        if colorChanged {
            updateColors()
        }
        if motionChanged {
            syncAnimationState()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncAnimationState()
    }

    override func layout() {
        super.layout()
        updatePathsIfNeeded()
    }

    private func updatePathsIfNeeded() {
        let size = bounds.size
        guard size.width > 0, size.height > 0, size != lastSize else { return }
        lastSize = size
        let paths = MorphAssistantFigure.paths(in: size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (idx, piece) in pieceLayers.enumerated() where paths.indices.contains(idx) {
            piece.frame = bounds
            piece.path = paths[idx].cgPath
        }
        CATransaction.commit()
    }

    private func updateColors() {
        var resolved: CGColor = nsColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = nsColor.cgColor
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for piece in pieceLayers {
            piece.fillColor = resolved
        }
        CATransaction.commit()
    }

    private func syncAnimationState() {
        let shouldAnimate = window != nil && isActive
        if shouldAnimate {
            guard !isAnimating else { return }
            isAnimating = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (idx, piece) in pieceLayers.enumerated() {
                piece.opacity = 1.0
                let anim = CAKeyframeAnimation(keyPath: "opacity")
                anim.values = Self.opacityValues
                anim.keyTimes = Self.keyTimes
                anim.duration = 1.1
                anim.repeatCount = .infinity
                anim.timeOffset = Self.phaseOffsets[idx]
                anim.isRemovedOnCompletion = false
                piece.add(anim, forKey: "morph.thinking.pulse")
            }
            CATransaction.commit()
        } else {
            isAnimating = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (idx, piece) in pieceLayers.enumerated() {
                piece.removeAnimation(forKey: "morph.thinking.pulse")
                piece.opacity = Self.staticOpacities[idx]
            }
            CATransaction.commit()
        }
    }
}
#else
private struct MorphThinkingMarkLayerRepresentable: UIViewRepresentable {
    let color: Color
    let isActive: Bool

    func makeUIView(context: Context) -> MorphThinkingMarkUIView {
        MorphThinkingMarkUIView(uiColor: UIColor(color), isActive: isActive)
    }

    func updateUIView(_ uiView: MorphThinkingMarkUIView, context: Context) {
        uiView.configure(uiColor: UIColor(color), isActive: isActive)
    }
}

private final class MorphThinkingMarkUIView: UIView {
    private let pieceLayers: [CAShapeLayer] = (0..<3).map { _ in
        let layer = CAShapeLayer()
        layer.fillRule = .evenOdd
        return layer
    }
    private var uiColor: UIColor
    private var isActive: Bool
    private var isAnimating = false
    private var lastSize: CGSize = .zero

    private static let opacityValues: [NSNumber] = (0...12).map { step in
        let angle = (Double(step) / 12.0) * 2.0 * .pi
        let wave = (1.0 - cos(angle)) * 0.5
        return NSNumber(value: 0.25 + 0.75 * wave)
    }
    private static let keyTimes: [NSNumber] = (0...12).map { NSNumber(value: Double($0) / 12.0) }
    private static let phaseOffsets: [CFTimeInterval] = [0.0, 0.22, 0.44]
    private static let staticOpacities: [Float] = [0.55, 0.95, 0.55]

    init(uiColor: UIColor, isActive: Bool) {
        self.uiColor = uiColor
        self.isActive = isActive
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        for (idx, piece) in pieceLayers.enumerated() {
            piece.opacity = Self.staticOpacities[idx]
            layer.addSublayer(piece)
        }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: MorphThinkingMarkUIView, _) in
            self.updateColors()
        }
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(uiColor: UIColor, isActive: Bool) {
        let colorChanged = self.uiColor != uiColor
        let motionChanged = self.isActive != isActive
        self.uiColor = uiColor
        self.isActive = isActive
        if colorChanged {
            updateColors()
        }
        if motionChanged {
            syncAnimationState()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncAnimationState()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updatePathsIfNeeded()
    }

    private func updatePathsIfNeeded() {
        let size = bounds.size
        guard size.width > 0, size.height > 0, size != lastSize else { return }
        lastSize = size
        let paths = MorphAssistantFigure.paths(in: size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (idx, piece) in pieceLayers.enumerated() where paths.indices.contains(idx) {
            piece.frame = bounds
            piece.path = paths[idx].cgPath
        }
        CATransaction.commit()
    }

    private func updateColors() {
        let resolved = uiColor.resolvedColor(with: traitCollection).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for piece in pieceLayers {
            piece.fillColor = resolved
        }
        CATransaction.commit()
    }

    private func syncAnimationState() {
        let shouldAnimate = window != nil && isActive
        if shouldAnimate {
            guard !isAnimating else { return }
            isAnimating = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (idx, piece) in pieceLayers.enumerated() {
                piece.opacity = 1.0
                let anim = CAKeyframeAnimation(keyPath: "opacity")
                anim.values = Self.opacityValues
                anim.keyTimes = Self.keyTimes
                anim.duration = 1.1
                anim.repeatCount = .infinity
                anim.timeOffset = Self.phaseOffsets[idx]
                anim.isRemovedOnCompletion = false
                piece.add(anim, forKey: "morph.thinking.pulse")
            }
            CATransaction.commit()
        } else {
            isAnimating = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (idx, piece) in pieceLayers.enumerated() {
                piece.removeAnimation(forKey: "morph.thinking.pulse")
                piece.opacity = Self.staticOpacities[idx]
            }
            CATransaction.commit()
        }
    }
}
#endif

/// The chat header's identity: the assistant's figure alone, without its name beside it. The figure pulses while the
/// assistant works; `note` appears only when something needs attention, such as being offline. VoiceOver reads
/// `name`.
public struct MorphAssistantTitle: View {
    public let name: String
    public var note: String?
    public var isWorking: Bool
    public var mascotState: MorphMascotState?
    public var scale: AnymorphTypeScale
    public var markWidth: CGFloat

    public init(
        name: String,
        note: String? = nil,
        isWorking: Bool = false,
        mascotState: MorphMascotState? = nil,
        scale: AnymorphTypeScale = .callout,
        markWidth: CGFloat = 24
    ) {
        self.name = name
        self.note = note
        self.isWorking = isWorking
        self.mascotState = mascotState
        self.scale = scale
        self.markWidth = markWidth
    }

    public var body: some View {
        HStack(spacing: 8) {
            if let mascotState {
                MorphMascotView(state: mascotState, size: markWidth + 4, tightCrop: true)
            } else {
                MorphAssistantMark(width: markWidth, isWorking: isWorking)
            }
            if let note {
                Text(note)
                    .anymorphText(scale, weight: .base, color: AnymorphColor.fgTertiary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([name, mascotState?.displayName ?? (isWorking ? L("Working..") : nil), note].compactMap { $0 }.joined(separator: ", "))
    }
}

/// Grok Bot's composer: one rounded field on the conversation's foot with the add (+) menu before the text and
/// send at the end of its last line. On macOS the + sits inside the field; on iPhone it floats beside it, as in
/// Grok Bot's phone app. Return sends on macOS.
public struct MorphComposer<Accessory: View>: View {
    public let placeholder: String
    @Binding public var text: String
    public let isBusy: Bool
    private let focused: FocusState<Bool>.Binding
    public let onSubmit: () -> Void
    private let accessory: Accessory

    public init(
        placeholder: String,
        text: Binding<String>,
        isBusy: Bool,
        focused: FocusState<Bool>.Binding,
        onSubmit: @escaping () -> Void,
        @ViewBuilder accessory: () -> Accessory
    ) {
        self.placeholder = placeholder
        self._text = text
        self.isBusy = isBusy
        self.focused = focused
        self.onSubmit = onSubmit
        self.accessory = accessory()
    }

    private var canSend: Bool {
        !isBusy && text.hasNonWhitespaceContent
    }

    private var fieldShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: AnymorphRadius.panel, style: .continuous)
    }

    public var body: some View {
        let isFocused = focused.wrappedValue
        #if os(macOS)
        HStack(alignment: .bottom, spacing: 4) {
            accessory
            field
            sendButton
        }
        .padding(6)
        .morphSurfaceBackground(in: fieldShape, overlapsContent: true)
        .overlay(fieldShape.strokeBorder(isFocused ? AnymorphColor.strokeBase : AnymorphColor.strokeLight, lineWidth: 1))
        .morphMacFocusPreserveRegion()
        .animation(AnymorphMotion.fast, value: isFocused)
        #else
        HStack(alignment: .bottom, spacing: 8) {
            accessory
            HStack(alignment: .bottom, spacing: 4) {
                field
                sendButton
            }
            .padding(4)
            .morphSurfaceBackground(in: fieldShape, overlapsContent: true)
            .overlay(fieldShape.strokeBorder(isFocused ? AnymorphColor.strokeBase : AnymorphColor.strokeLight, lineWidth: 1))
        }
        .animation(AnymorphMotion.fast, value: isFocused)
        #endif
    }

    private var field: some View {
        TextField(placeholder, text: $text, axis: .vertical)
            .textFieldStyle(.plain)
            .font(AnymorphFonts.font(.reading, weight: .base))
            .foregroundStyle(AnymorphColor.fgPrimary)
            .lineLimit(1...8)
            .focused(focused)
            .onSubmit { if canSend { onSubmit() } }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .frame(minHeight: 32)
    }

    private var sendButton: some View {
        Button(action: onSubmit) {
            Image(systemName: "arrow.up")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(canSend ? AnymorphColor.fgInverse : AnymorphColor.fgQuaternary)
                .frame(width: 32, height: 32)
                .background(Circle().fill(canSend ? AnymorphColor.bgInverse : AnymorphColor.bgDisabled))
                .contentShape(Circle())
        }
        .buttonStyle(.morphPlain)
        .disabled(!canSend)
        .accessibilityLabel(L("Send"))
        .animation(AnymorphMotion.fast, value: canSend)
    }
}

/// Plain-language names for assistant tools. Tool ids never reach the screen.
public enum MorphToolCopy {
    /// Older activity keeps the names tools had before: list_recent_gmail, list_slack_channels.
    public static func label(for tool: String) -> String {
        switch baseName(tool) {
        case "schedule_wakeup", "schedule_create": return L("Schedule routine")
        case "schedule_list": return L("Check routines")
        case "schedule_delete": return L("Stop routine")
        case "scheduled_wake": return L("Scheduled check")
        case "search_gmail", "list_recent_gmail": return L("Check email")
        case "gmail_search": return L("Search email")
        case "gmail_read_thread": return L("Read email")
        case "gmail_list_drafts": return L("List email drafts")
        case "gmail_create_draft": return L("Save email draft")
        case "gmail_update_draft": return L("Update email draft")
        case "gmail_delete_draft": return L("Delete email draft")
        case "gmail_send_message": return L("Send email")
        case "gmail_send_draft": return L("Send email draft")
        case "list_calendar_events", "calendar_list_events": return L("Check calendar")
        case "team_list_rooms": return L("List team rooms")
        case "team_read_messages": return L("Read team messages")
        case "team_read_thread": return L("Read team thread")
        case "team_read_attachment": return L("Read team attachment")
        case "team_search": return L("Search team messages")
        case "team_post_message": return L("Send team message")
        case "list_slack_channels", "slack_list_conversations": return L("Check Slack")
        case "slack_read_conversation": return L("Read Slack Conversation")
        case "slack_read_file": return L("Read Slack file")
        case "slack_post_message": return L("Send Slack message")
        case "slack_upload_file": return L("Upload Slack file")
        case let name where name.hasPrefix("linear_"): return L("Linear Task")
        case let name where name.hasPrefix("github_"): return L("GitHub Task")
        case let name where name.hasPrefix("browser_"): return L("Web Browser Task")
        default: return L("Action")
        }
    }

    public static func icon(for tool: String) -> String {
        switch baseName(tool) {
        case "schedule_wakeup", "scheduled_wake", "schedule_create", "schedule_list", "schedule_delete": return "clock"
        case "search_gmail", "list_recent_gmail", "gmail_search", "gmail_read_thread", "gmail_list_drafts", "gmail_create_draft", "gmail_update_draft", "gmail_delete_draft": return "envelope"
        case "gmail_send_message", "gmail_send_draft": return "paperplane"
        case "list_calendar_events", "calendar_list_events": return "calendar"
        case "team_list_rooms", "team_read_messages", "team_read_thread": return "bubble.left"
        case "team_search": return "magnifyingglass"
        case "team_read_attachment", "slack_read_file", "slack_upload_file": return "paperclip"
        case "team_post_message", "slack_post_message": return "paperplane"
        case "list_slack_channels", "slack_list_conversations", "slack_read_conversation": return "number"
        case let name where name.hasPrefix("browser_"): return "globe"
        default: return "circle"
        }
    }

    /// The service a tool reaches, shown by its logo in place of the symbol; nil for Morph's own tools.
    public static func brand(for tool: String) -> MorphBrand? {
        switch baseName(tool) {
        case "search_gmail", "list_recent_gmail": return .gmail
        case let name where name.hasPrefix("gmail_"): return .gmail
        case "list_calendar_events": return .googleCalendar
        case let name where name.hasPrefix("calendar_"): return .googleCalendar
        case "list_slack_channels": return .slack
        case let name where name.hasPrefix("slack_"): return .slack
        case let name where name.hasPrefix("linear_"): return .linear
        case let name where name.hasPrefix("github_"): return .github
        case let name where name.hasPrefix("team_"): return .morph
        default: return nil
        }
    }

    /// The tool's own name. Strips MCP / plugin gateway prefixes.
    private static func baseName(_ tool: String) -> String {
        for prefix in ["morph-plugins.", "mcp__morph-plugins__", "mcp__morph-browser__"] {
            if tool.hasPrefix(prefix) {
                return String(tool.dropFirst(prefix.count))
            }
        }
        return tool
    }
}

/// The small icon in front of a tool step or an activity row: the logo of the service the tool reached, the
/// symbol of one of Morph's own tools, or a warning circle when it failed. It sits on the line's text baseline.
public struct MorphToolIcon: View {
    public let tool: String
    public let failed: Bool
    public let weight: Font.Weight

    public init(tool: String, failed: Bool = false, weight: Font.Weight = .regular) {
        self.tool = tool
        self.failed = failed
        self.weight = weight
    }

    public var body: some View {
        Group {
            if !failed, let brand = MorphToolCopy.brand(for: tool) {
                MorphBrandMark(brand, size: 12, color: AnymorphColor.fgTertiary)
                    .alignmentGuide(.firstTextBaseline) { $0.height * 0.88 }
            } else {
                Image(systemName: failed ? "exclamationmark.circle" : MorphToolCopy.icon(for: tool))
                    .font(.system(size: 11, weight: weight))
                    .foregroundStyle(AnymorphColor.fgTertiary)
            }
        }
        .frame(width: 14)
    }
}

/// Marks inline-code runs inside `MorphMarkdownText` so `MorphMarkdownTextRenderer` draws rounded pills
/// behind them without injecting extra space characters into copied text.
private struct MorphInlineCodePillAttribute: TextAttribute, Equatable, Sendable {
    let chipId: Int
    /// True on the slice carrying the trailing kern so the renderer does not double-pad the right edge.
    let hasTrailingKern: Bool
    /// Extra outer gap baked into the trailing kern when a non-space character (e.g. a Korean particle) follows immediately.
    let trailingTrim: CGFloat
}

/// Draws only the rounded, lightly bordered pills behind inline code runs so it can sit behind a selectable
/// `Text` (SwiftUI skips `TextRenderer` on `.textSelection(.enabled)` text on macOS 15) without double-drawing glyphs.
private struct MorphMarkdownPillBackgroundRenderer: TextRenderer {
    let fillColor: Color
    let strokeColor: Color

    func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
        let hPad: CGFloat = 3.5
        let vPad: CGFloat = 1.5
        let radius: CGFloat = 4.5
        let fillShading = ctx.resolve(.color(fillColor))
        let strokeShading = ctx.resolve(.color(strokeColor))

        for line in layout {
            var activeChipId: Int? = nil
            var activeRect: CGRect = .null
            var activeHasTrailingKern = false
            var activeTrailingTrim: CGFloat = 0

            func flushChip() {
                guard activeChipId != nil, !activeRect.isNull else { return }
                let rightExtra: CGFloat = activeHasTrailingKern ? -activeTrailingTrim : hPad
                let pillRect = CGRect(
                    x: activeRect.minX - hPad,
                    y: activeRect.minY - vPad,
                    width: max(0, activeRect.width + hPad + rightExtra),
                    height: activeRect.height + vPad * 2
                )
                let path = Path(roundedRect: pillRect, cornerRadius: radius, style: .continuous)
                ctx.fill(path, with: fillShading)
                ctx.stroke(path, with: strokeShading, lineWidth: 0.75)
                activeChipId = nil
                activeRect = .null
                activeHasTrailingKern = false
                activeTrailingTrim = 0
            }

            for run in line {
                if let attr = run[MorphInlineCodePillAttribute.self] {
                    let runRect = run.typographicBounds.rect
                    if activeChipId == attr.chipId {
                        activeRect = activeRect.union(runRect)
                        activeHasTrailingKern = activeHasTrailingKern || attr.hasTrailingKern
                        activeTrailingTrim = max(activeTrailingTrim, attr.trailingTrim)
                    } else {
                        flushChip()
                        activeChipId = attr.chipId
                        activeRect = runRect
                        activeHasTrailingKern = attr.hasTrailingKern
                        activeTrailingTrim = attr.trailingTrim
                    }
                } else {
                    flushChip()
                }
            }
            flushChip()
        }
    }
}

/// Applies Anymorph monochrome Find highlights (soft neutral tint for matches, high-contrast inverse for the active match)
/// to an `AttributedString` using UTF-16 ranges produced by `CodeThreadFind`.
enum MorphFindTextHighlight {
    static func apply(to attributed: AttributedString, ranges: [CodeFindRange]) -> AttributedString {
        guard !ranges.isEmpty else { return attributed }
        var result = attributed
        let plain = String(result.characters)
        let utf16 = plain.utf16
        let total = utf16.count
        let ordered = ranges.count > 1 ? ranges.sorted { $0.range.lowerBound < $1.range.lowerBound } : ranges
        var cursorOffset = 0
        var cursorIndex = utf16.startIndex
        for item in ordered {
            let lower = max(0, item.range.lowerBound)
            let upper = min(total, item.range.upperBound)
            guard lower < upper else { continue }
            let uStart: String.UTF16View.Index
            if lower >= cursorOffset {
                uStart = utf16.index(cursorIndex, offsetBy: lower - cursorOffset)
            } else {
                uStart = utf16.index(utf16.startIndex, offsetBy: lower)
            }
            let uEnd = utf16.index(uStart, offsetBy: upper - lower)
            cursorOffset = upper
            cursorIndex = uEnd
            guard let sStart = String.Index(uStart, within: plain),
                  let sEnd = String.Index(uEnd, within: plain),
                  let aStart = AttributedString.Index(sStart, within: result),
                  let aEnd = AttributedString.Index(sEnd, within: result) else {
                continue
            }
            if item.isActive {
                result[aStart..<aEnd].backgroundColor = AnymorphColor.bgInverse
                result[aStart..<aEnd].foregroundColor = AnymorphColor.fgInverse
            } else {
                result[aStart..<aEnd].backgroundColor = AnymorphColor.findMatchFill
            }
        }
        return result
    }

    static func highlighted(_ plain: String, ranges: [CodeFindRange]) -> AttributedString {
        apply(to: AttributedString(plain), ranges: ranges)
    }

    static func sliceRanges(_ ranges: [CodeFindRange], segmentOffset: Int, segmentLength: Int) -> [CodeFindRange] {
        guard !ranges.isEmpty, segmentLength > 0 else { return [] }
        let segEnd = segmentOffset + segmentLength
        var sliced: [CodeFindRange] = []
        for item in ranges {
            let lower = max(item.range.lowerBound, segmentOffset)
            let upper = min(item.range.upperBound, segEnd)
            if lower < upper {
                sliced.append(CodeFindRange(
                    range: (lower - segmentOffset)..<(upper - segmentOffset),
                    isActive: item.isActive
                ))
            }
        }
        return sliced
    }
}

#if os(macOS)
/// Scrolls enclosing AppKit scroll views (both vertical conversation and nested horizontal code/table scrollers)
/// so a specific match rect lands comfortably in view, clear of the floating find bar.
@MainActor
enum MorphAppKitScroll {
    private static let findBarTopClearance: CGFloat = 54
    private static let comfortPadding: CGFloat = 28

    static func scrollRectToVisibleCenter(
        _ rectInSource: NSRect,
        in sourceView: NSView,
        alwaysCenter: Bool = true,
        preferTopForTallRect: Bool = false
    ) {
        guard sourceView.window != nil else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        var current: NSView? = sourceView
        var handledVertical = false
        var handledHorizontal = false

        while let scrollView = current?.enclosingScrollView {
            guard let documentView = scrollView.documentView else {
                current = scrollView.superview
                continue
            }
            let clipView = scrollView.contentView
            let clipBounds = clipView.bounds
            let docBounds = documentView.bounds
            let insets = scrollView.contentInsets
            let rectInDoc = documentView.convert(rectInSource, from: sourceView)

            let scrollableX = docBounds.width > (clipBounds.width - insets.left - insets.right) + 1
            let scrollableY = docBounds.height > (clipBounds.height - insets.top - insets.bottom) + 1

            var nextOrigin = clipBounds.origin
            var needsScroll = false

            if scrollableX && !handledHorizontal {
                let minX = docBounds.minX - insets.left
                let maxX = max(minX, docBounds.maxX - clipBounds.width + insets.right)
                let visibleMinX = clipBounds.minX + insets.left
                let visibleMaxX = clipBounds.maxX - insets.right
                let visibleWidth = max(1, visibleMaxX - visibleMinX)
                let alreadyVisible = rectInDoc.minX >= visibleMinX + 16 && rectInDoc.maxX <= visibleMaxX - 16
                if alwaysCenter || !alreadyVisible {
                    let desiredX = rectInDoc.midX - insets.left - visibleWidth / 2
                    let clampedX = min(max(desiredX, minX), maxX)
                    if abs(clampedX - clipBounds.origin.x) > 1 {
                        nextOrigin.x = clampedX
                        needsScroll = true
                    }
                }
                handledHorizontal = true
            }

            if scrollableY && !handledVertical {
                let topPad = insets.top + findBarTopClearance
                let bottomPad = insets.bottom
                if documentView.isFlipped {
                    let minY = docBounds.minY - insets.top
                    let maxY = max(minY, docBounds.maxY - clipBounds.height + insets.bottom)
                    let safeMinY = clipBounds.minY + topPad
                    let safeMaxY = clipBounds.maxY - bottomPad
                    let safeHeight = max(1, safeMaxY - safeMinY)
                    let alreadyVisible =
                        rectInDoc.minY >= safeMinY + comfortPadding && rectInDoc.maxY <= safeMaxY - comfortPadding
                    if alwaysCenter || !alreadyVisible {
                        let desiredY: CGFloat
                        if preferTopForTallRect && rectInDoc.height > safeHeight * 0.5 {
                            desiredY = rectInDoc.minY - topPad - comfortPadding
                        } else {
                            desiredY = rectInDoc.midY - topPad - safeHeight / 2
                        }
                        let clampedY = min(max(desiredY, minY), maxY)
                        if abs(clampedY - clipBounds.origin.y) > 1 {
                            nextOrigin.y = clampedY
                            needsScroll = true
                        }
                    }
                } else {
                    let minY = docBounds.minY - insets.bottom
                    let maxY = max(minY, docBounds.maxY - clipBounds.height + insets.top)
                    let safeMinY = clipBounds.minY + bottomPad
                    let safeMaxY = clipBounds.maxY - topPad
                    let safeHeight = max(1, safeMaxY - safeMinY)
                    let alreadyVisible =
                        rectInDoc.minY >= safeMinY + comfortPadding && rectInDoc.maxY <= safeMaxY - comfortPadding
                    if alwaysCenter || !alreadyVisible {
                        let desiredY: CGFloat
                        if preferTopForTallRect && rectInDoc.height > safeHeight * 0.5 {
                            desiredY = rectInDoc.maxY + topPad + comfortPadding - clipBounds.height
                        } else {
                            desiredY = rectInDoc.midY - bottomPad - safeHeight / 2
                        }
                        let clampedY = min(max(desiredY, minY), maxY)
                        if abs(clampedY - clipBounds.origin.y) > 1 {
                            nextOrigin.y = clampedY
                            needsScroll = true
                        }
                    }
                }
                handledVertical = true
            }

            if needsScroll {
                if reduceMotion {
                    clipView.scroll(to: nextOrigin)
                    scrollView.reflectScrolledClipView(clipView)
                } else {
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0.18
                        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        ctx.allowsImplicitAnimation = true
                        clipView.animator().setBoundsOrigin(nextOrigin)
                    } completionHandler: {
                        Task { @MainActor in
                            scrollView.reflectScrolledClipView(clipView)
                        }
                    }
                }
            }

            if handledVertical && handledHorizontal {
                break
            }
            current = scrollView.superview
        }
    }

    /// Smoothly aligns `rectInSource`'s top edge just beneath `topClearance` in the enclosing vertical scroll view
    /// (used for Space `#heading-slug` anchor links and Table of Contents jumps).
    static func scrollRectToTop(
        _ rectInSource: NSRect,
        in sourceView: NSView,
        topClearance: CGFloat = 20
    ) {
        guard sourceView.window != nil else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        var current: NSView? = sourceView
        while let scrollView = current?.enclosingScrollView {
            guard let documentView = scrollView.documentView else {
                current = scrollView.superview
                continue
            }
            let clipView = scrollView.contentView
            let clipBounds = clipView.bounds
            let docBounds = documentView.bounds
            let insets = scrollView.contentInsets
            let scrollableY = docBounds.height > (clipBounds.height - insets.top - insets.bottom) + 1
            guard scrollableY else {
                current = scrollView.superview
                continue
            }
            let rectInDoc = documentView.convert(rectInSource, from: sourceView)
            var nextOrigin = clipBounds.origin
            let effectiveTop = insets.top + topClearance
            if documentView.isFlipped {
                let minY = docBounds.minY - insets.top
                let maxY = max(minY, docBounds.maxY - clipBounds.height + insets.bottom)
                nextOrigin.y = min(max(rectInDoc.minY - effectiveTop, minY), maxY)
            } else {
                let minY = docBounds.minY - insets.bottom
                let maxY = max(minY, docBounds.maxY - clipBounds.height + insets.top)
                nextOrigin.y = min(max(rectInDoc.maxY + effectiveTop - clipBounds.height, minY), maxY)
            }
            if abs(nextOrigin.y - clipBounds.origin.y) > 1 {
                if reduceMotion {
                    clipView.scroll(to: nextOrigin)
                    scrollView.reflectScrolledClipView(clipView)
                } else {
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0.20
                        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        ctx.allowsImplicitAnimation = true
                        clipView.animator().setBoundsOrigin(nextOrigin)
                    } completionHandler: {
                        Task { @MainActor in
                            scrollView.reflectScrolledClipView(clipView)
                        }
                    }
                }
            }
            return
        }
    }
}

/// Raises AppKit's default 10pt `verticalLineScroll` on an enclosing `NSScrollView` so notched mouse wheels and
/// scrollbar arrows advance by a comfortable step without altering trackpad gestures.
struct MorphMacScrollLineStepBridge: NSViewRepresentable {
    let verticalLineScroll: CGFloat

    func makeNSView(context: Context) -> BridgeView {
        let view = BridgeView(frame: .zero)
        view.verticalLineScroll = verticalLineScroll
        return view
    }

    func updateNSView(_ nsView: BridgeView, context: Context) {
        nsView.verticalLineScroll = verticalLineScroll
        nsView.applyIfReady()
    }

    final class BridgeView: NSView {
        var verticalLineScroll: CGFloat = 36

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyIfReady()
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            applyIfReady()
        }

        func applyIfReady() {
            guard let sv = enclosingScrollView else { return }
            if abs(sv.verticalLineScroll - verticalLineScroll) > 0.5 {
                sv.verticalLineScroll = verticalLineScroll
            }
        }
    }
}

extension View {
    func morphMacScrollLineStep(_ points: CGFloat = 36) -> some View {
        background(MorphMacScrollLineStepBridge(verticalLineScroll: points).frame(width: 0, height: 0).allowsHitTesting(false))
    }
}

/// Invisible background probe mounted only on the active non-prose Find match (code line, table cell, request bubble,
/// or system note) so macOS scrolls both vertical and nested horizontal scroll views precisely to that element.
struct MorphFindScrollProbe: NSViewRepresentable {
    let focusToken: Int
    var alwaysCenter: Bool = true

    func makeNSView(context: Context) -> ProbeNSView {
        ProbeNSView()
    }

    func updateNSView(_ nsView: ProbeNSView, context: Context) {
        nsView.triggerScroll(token: focusToken, alwaysCenter: alwaysCenter)
    }

    final class ProbeNSView: NSView {
        private var lastFocusedToken = 0
        private var pendingToken = 0
        private var pendingAlwaysCenter = true

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func triggerScroll(token: Int, alwaysCenter: Bool) {
            guard token > 0, token != lastFocusedToken else { return }
            pendingToken = token
            pendingAlwaysCenter = alwaysCenter
            guard window != nil else { return }
            scheduleScroll()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, pendingToken > 0, pendingToken != lastFocusedToken {
                scheduleScroll()
            }
        }

        private func scheduleScroll() {
            let token = pendingToken
            let alwaysCenter = pendingAlwaysCenter
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, self.pendingToken == token, self.lastFocusedToken != token else { return }
                self.lastFocusedToken = token
                MorphAppKitScroll.scrollRectToVisibleCenter(self.bounds, in: self, alwaysCenter: alwaysCenter)
            }
        }
    }
}
#else
struct MorphFindScrollProbe: View {
    let focusToken: Int
    var alwaysCenter: Bool = true

    var body: some View { EmptyView() }
}
#endif

/// O(1) two-generation bounded cache (hot `current` + warm `previous`) that avoids O(N log N) sorting
/// under locks and lets callers drop evicted generations outside critical sections.
struct MorphBoundedCache<Key: Hashable, Value> {
    private var current: [Key: Value] = [:]
    private var previous: [Key: Value] = [:]
    private let halfLimit: Int

    init(maxEntries: Int) {
        self.halfLimit = max(1, maxEntries / 2)
    }

    var count: Int {
        current.count + previous.count
    }

    mutating func value(forKey key: Key) -> Value? {
        let result = valueWithEvicted(forKey: key)
        return result.value
    }

    mutating func valueWithEvicted(forKey key: Key) -> (value: Value?, evicted: [Key: Value]?) {
        if let hit = current[key] {
            return (hit, nil)
        }
        if let hit = previous[key] {
            var evicted: [Key: Value]?
            if current.count >= halfLimit {
                evicted = previous
                previous = current
                current = [:]
                current.reserveCapacity(halfLimit)
            }
            current[key] = hit
            return (hit, evicted)
        }
        return (nil, nil)
    }

    @discardableResult
    mutating func insert(_ value: Value, forKey key: Key) -> [Key: Value]? {
        var evicted: [Key: Value]?
        if current[key] == nil, current.count >= halfLimit {
            evicted = previous
            previous = current
            current = [:]
            current.reserveCapacity(halfLimit)
        }
        current[key] = value
        return evicted
    }

    mutating func mutateValue(forKey key: Key, _ mutate: (inout Value) -> Void) -> (found: Bool, evicted: [Key: Value]?) {
        if var existing = current[key] {
            mutate(&existing)
            current[key] = existing
            return (true, nil)
        }
        if var existing = previous[key] {
            mutate(&existing)
            let evicted = insert(existing, forKey: key)
            return (true, evicted)
        }
        return (false, nil)
    }

    @discardableResult
    mutating func trim() -> [Key: Value] {
        let evicted = previous
        previous.removeAll(keepingCapacity: false)
        return evicted
    }

    @discardableResult
    mutating func removeAll() -> ([Key: Value], [Key: Value]) {
        let oldCurrent = current
        let oldPrevious = previous
        current.removeAll(keepingCapacity: false)
        previous.removeAll(keepingCapacity: false)
        return (oldCurrent, oldPrevious)
    }
}

/// Fast byte-exact document key shared between `RenderCache` and `MorphSelectableMarkdownContent` so
/// selectable prose segments look up by `(documentKey, segmentId, ...)` in O(1) without hashing `[Block]`.
struct MorphMarkdownDocumentCacheKey: Hashable, Sendable {
    let markdownKey: ByteExactKey
    let skipDuplicateTitle: String?
    let preserveLineBreaks: Bool
}

/// Lightweight Markdown renderer for assistant replies and Space documents.
/// Handles headings, bullet and numbered lists, quotes, fenced code, rules, tables, inline images and inline styles.
/// Scroll target instructing `MorphMarkdownText` to jump cleanly to a specific heading block (`#anchor` or TOC).
public struct MorphMarkdownHeadingScrollTarget: Equatable, Sendable {
    public let blockId: Int
    public let seq: Int
    public let topInset: CGFloat

    public init(blockId: Int, seq: Int, topInset: CGFloat = 0) {
        self.blockId = blockId
        self.seq = seq
        self.topInset = topInset
    }
}

public struct MorphMarkdownText: View, Equatable {
    public let markdown: String
    public var scale: AnymorphTypeScale
    public var skipDuplicateTitle: String?
    public var preserveLineBreaks: Bool
    public var cacheParse: Bool
    public var defaultColor: Color
    public var imageLoader: ((String) async -> Data?)?
    public var onTapImage: ((String, Data) -> Void)?
    /// Draws runs of prose (paragraphs, headings, lists, quotes, rules) as one AppKit/UIKit text view each so a
    /// drag selects across paragraphs and list items and copies clean plain text. Code blocks, tables and images stay
    /// separate blocks and end a prose selection.
    public var selectableText: Bool
    /// Stable message identifier used to anchor SwiftUI find scroll targets without recreating views when find opens.
    public var findMessageId: String?
    /// Per-message find match ranges and focus state (nil when no matches exist in this message).
    public var findState: CodeMessageFindState?
    /// Which container (final answer or a specific work-log note) this Markdown view renders, for quote-jump targeting.
    public var quoteJumpContainer: CodeQuoteLocation.Container
    /// Per-message quote jump target (nil for every row except the one being jumped to).
    public var quoteJumpTarget: CodeMessageQuoteJumpTarget?
    /// Optional heading scroll request (`#heading-slug` anchor or Table of Contents item).
    public var headingScrollTarget: MorphMarkdownHeadingScrollTarget?
    public var imageHints: [String: CodeTurnImageSupport.MarkdownImageHint]
    public var onTapImageSource: ((String, Data, String) -> Void)?
    /// Uses `LazyVStack` and heading-chunked prose segments for very large standalone documents (e.g. Space wiki docs).
    public var lazyBlocks: Bool
    private let quoteScope: [Int]
    private let hasImageLoader: Bool
    private let hasOnTapImage: Bool
    private let hasOnTapImageSource: Bool
    /// Opens `path:line` references in Morph's reader when the conversation provides it.
    @Environment(\.morphOpenFileLocation) private var openFileLocation
    /// Sizes the selectable text on the same pixel grid SwiftUI sizes `Text` on.
    @Environment(\.displayScale) private var displayScale

    public nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.markdown.isByteEqual(to: rhs.markdown)
            && lhs.scale == rhs.scale
            && lhs.skipDuplicateTitle == rhs.skipDuplicateTitle
            && lhs.preserveLineBreaks == rhs.preserveLineBreaks
            && lhs.cacheParse == rhs.cacheParse
            && lhs.defaultColor == rhs.defaultColor
            && lhs.selectableText == rhs.selectableText
            && lhs.findMessageId == rhs.findMessageId
            && lhs.findState == rhs.findState
            && lhs.quoteJumpContainer == rhs.quoteJumpContainer
            && lhs.quoteJumpTarget == rhs.quoteJumpTarget
            && lhs.headingScrollTarget == rhs.headingScrollTarget
            && lhs.lazyBlocks == rhs.lazyBlocks
            && lhs.quoteScope == rhs.quoteScope
            && lhs.imageHints == rhs.imageHints
            && lhs.hasImageLoader == rhs.hasImageLoader
            && lhs.hasOnTapImage == rhs.hasOnTapImage
            && lhs.hasOnTapImageSource == rhs.hasOnTapImageSource
    }

    public init(
        _ markdown: String,
        scale: AnymorphTypeScale = .reading,
        skipDuplicateTitle: String? = nil,
        preserveLineBreaks: Bool = false,
        cacheParse: Bool = true,
        defaultColor: Color = AnymorphColor.fgReading,
        imageLoader: ((String) async -> Data?)? = nil,
        imageHints: [String: CodeTurnImageSupport.MarkdownImageHint] = [:],
        onTapImage: ((String, Data) -> Void)? = nil,
        onTapImageSource: ((String, Data, String) -> Void)? = nil,
        selectableText: Bool = false,
        findMessageId: String? = nil,
        findState: CodeMessageFindState? = nil,
        quoteJumpContainer: CodeQuoteLocation.Container = .answer,
        quoteJumpTarget: CodeMessageQuoteJumpTarget? = nil,
        headingScrollTarget: MorphMarkdownHeadingScrollTarget? = nil,
        lazyBlocks: Bool = false
    ) {
        self.init(
            markdown,
            scale: scale,
            skipDuplicateTitle: skipDuplicateTitle,
            preserveLineBreaks: preserveLineBreaks,
            cacheParse: cacheParse,
            defaultColor: defaultColor,
            imageLoader: imageLoader,
            imageHints: imageHints,
            onTapImage: onTapImage,
            onTapImageSource: onTapImageSource,
            selectableText: selectableText,
            findMessageId: findMessageId,
            findState: findState,
            quoteJumpContainer: quoteJumpContainer,
            quoteJumpTarget: quoteJumpTarget,
            headingScrollTarget: headingScrollTarget,
            lazyBlocks: lazyBlocks,
            quoteScope: []
        )
    }

    private init(
        _ markdown: String,
        scale: AnymorphTypeScale,
        skipDuplicateTitle: String?,
        preserveLineBreaks: Bool,
        cacheParse: Bool,
        defaultColor: Color,
        imageLoader: ((String) async -> Data?)?,
        imageHints: [String: CodeTurnImageSupport.MarkdownImageHint],
        onTapImage: ((String, Data) -> Void)?,
        onTapImageSource: ((String, Data, String) -> Void)?,
        selectableText: Bool,
        findMessageId: String?,
        findState: CodeMessageFindState?,
        quoteJumpContainer: CodeQuoteLocation.Container,
        quoteJumpTarget: CodeMessageQuoteJumpTarget?,
        headingScrollTarget: MorphMarkdownHeadingScrollTarget? = nil,
        lazyBlocks: Bool = false,
        quoteScope: [Int]
    ) {
        self.markdown = markdown
        self.scale = scale
        self.skipDuplicateTitle = skipDuplicateTitle
        self.preserveLineBreaks = preserveLineBreaks
        self.cacheParse = cacheParse
        self.defaultColor = defaultColor
        self.imageLoader = imageLoader
        self.imageHints = imageHints
        self.onTapImage = onTapImage
        self.onTapImageSource = onTapImageSource
        self.selectableText = selectableText
        self.findMessageId = findMessageId
        self.findState = findState
        self.quoteJumpContainer = quoteJumpContainer
        self.quoteJumpTarget = quoteJumpTarget
        self.headingScrollTarget = headingScrollTarget
        self.lazyBlocks = lazyBlocks
        self.quoteScope = quoteScope
        self.hasImageLoader = imageLoader != nil
        self.hasOnTapImage = onTapImage != nil
        self.hasOnTapImageSource = onTapImageSource != nil
    }

    typealias InlineImage = MorphMarkdownInlineImage
    typealias Block = MorphMarkdownBlock

    /// A lone image gets more height than one of several, which share a line while they fit.
    private static let singleImageMaxHeight: CGFloat = MorphInlineImageView.singleMaxHeight
    private static let groupedImageMaxHeight: CGFloat = MorphInlineImageView.groupedMaxHeight

    nonisolated static func numberedMarker(_ line: String) -> (marker: String, rest: String)? {
        MorphMarkdownLayout.parseNumberedMarker(line)
    }

    private typealias ParseCacheKey = MorphMarkdownDocumentCacheKey

    private struct InlineCacheKey: Hashable, Sendable {
        let rawKey: ByteExactKey
        let linkFiles: Bool
        let scale: AnymorphTypeScale
    }

    private struct InlineSegment: Sendable {
        let slice: AttributedString
        let pill: MorphInlineCodePillAttribute?
    }

    private struct RenderedInline: Sendable {
        let fullAttributed: AttributedString
        let segments: [InlineSegment]
        let hasPills: Bool
    }

    private final class ParsedDocument: @unchecked Sendable {
        let cacheKey: MorphMarkdownDocumentCacheKey
        let blocks: [Block]
        let preserveLineBreaks: Bool
        private let lock = NSLock()
        private var _segments: [MorphMarkdownSelectableSegment]?
        private var _lazySegments: [MorphMarkdownSelectableSegment]?
        private var _headings: [MorphMarkdownHeading]?

        init(cacheKey: MorphMarkdownDocumentCacheKey, blocks: [Block], preserveLineBreaks: Bool) {
            self.cacheKey = cacheKey
            self.blocks = blocks
            self.preserveLineBreaks = preserveLineBreaks
        }

        var segments: [MorphMarkdownSelectableSegment] {
            lock.lock()
            if let cached = _segments {
                lock.unlock()
                return cached
            }
            lock.unlock()
            let built = MorphMarkdownDocument.selectableSegments(blocks, preserveLineBreaks: preserveLineBreaks)
            lock.lock()
            if let existing = _segments {
                lock.unlock()
                return existing
            }
            _segments = built
            lock.unlock()
            return built
        }

        var lazySegments: [MorphMarkdownSelectableSegment] {
            lock.lock()
            if let cached = _lazySegments {
                lock.unlock()
                return cached
            }
            lock.unlock()
            let built = Self.buildHeadingChunkedSegments(blocks: blocks, preserveLineBreaks: preserveLineBreaks)
            lock.lock()
            if let existing = _lazySegments {
                lock.unlock()
                return existing
            }
            _lazySegments = built
            lock.unlock()
            return built
        }

        var headings: [MorphMarkdownHeading] {
            lock.lock()
            if let cached = _headings {
                lock.unlock()
                return cached
            }
            lock.unlock()
            let built = MorphMarkdownDocument.extractHeadings(from: blocks)
            lock.lock()
            if let existing = _headings {
                lock.unlock()
                return existing
            }
            _headings = built
            lock.unlock()
            return built
        }

        private static func buildHeadingChunkedSegments(
            blocks: [Block],
            preserveLineBreaks: Bool
        ) -> [MorphMarkdownSelectableSegment] {
            var segments: [MorphMarkdownSelectableSegment] = []
            var run: [Block] = []
            var runGap: Double = 0
            var runBytes = 0

            func approxBytes(_ block: Block) -> Int {
                switch block {
                case .heading(_, _, let text), .paragraph(_, let text), .quote(_, let text),
                     .bullet(_, _, let text), .task(_, _, _, let text), .numbered(_, _, _, let text):
                    return text.utf8.count
                case .rule:
                    return 16
                case .code, .images, .table, .math:
                    return 0
                }
            }

            func flush() {
                guard let first = run.first else { return }
                segments.append(MorphMarkdownSelectableSegment(id: first.id, topGap: runGap, content: .text(run)))
                run = []
                runBytes = 0
            }

            for (index, block) in blocks.enumerated() {
                let previous = index > 0 ? blocks[index - 1].layoutKind : nil
                let gap = MorphMarkdownLayout.topSpacing(previous: previous, current: block.layoutKind)
                if MorphMarkdownDocument.isProse(block, preserveLineBreaks: preserveLineBreaks) {
                    if case .heading = block, !run.isEmpty {
                        flush()
                    }
                    let blockBytes = approxBytes(block)
                    if !run.isEmpty,
                       (run.count >= MorphMarkdownDocument.maxBlocksPerProseSegment
                        || runBytes + blockBytes > MorphMarkdownDocument.maxUTF8BytesPerProseSegment) {
                        flush()
                    }
                    if run.isEmpty { runGap = gap }
                    run.append(block)
                    runBytes += blockBytes
                } else {
                    flush()
                    segments.append(MorphMarkdownSelectableSegment(id: block.id, topGap: gap, content: .block(block)))
                }
            }
            flush()
            return segments
        }
    }

    private final class RenderCache: @unchecked Sendable {
        static let shared = RenderCache()
        private let lock = NSLock()
        private var docsCache = MorphBoundedCache<ParseCacheKey, ParsedDocument>(maxEntries: 1024)
        private var inlineCache = MorphBoundedCache<InlineCacheKey, RenderedInline>(maxEntries: 4096)

        func clear() {
            lock.lock()
            let evictedDocs = docsCache.removeAll()
            let evictedInline = inlineCache.removeAll()
            lock.unlock()
            _ = (evictedDocs, evictedInline)
        }

        func trim(aggressive: Bool) {
            if aggressive {
                clear()
                return
            }
            lock.lock()
            let evictedDocs = docsCache.trim()
            let evictedInline = inlineCache.trim()
            lock.unlock()
            _ = (evictedDocs, evictedInline)
        }

        func parsed(
            for markdown: String,
            skipDuplicateTitle: String?,
            preserveLineBreaks: Bool,
            cache: Bool = true,
            includeSelectableSegments: Bool = false,
            includeHeadings: Bool = false
        ) -> ParsedDocument {
            let key = ParseCacheKey(
                markdownKey: ByteExactKey(markdown),
                skipDuplicateTitle: skipDuplicateTitle,
                preserveLineBreaks: preserveLineBreaks
            )
            if !cache {
                let blocks = MorphMarkdownText.parse(markdown, skipDuplicateTitle: skipDuplicateTitle, preserveLineBreaks: preserveLineBreaks)
                let doc = ParsedDocument(cacheKey: key, blocks: blocks, preserveLineBreaks: preserveLineBreaks)
                if includeSelectableSegments { _ = doc.segments }
                if includeHeadings { _ = doc.headings }
                return doc
            }
            lock.lock()
            let lookup = docsCache.valueWithEvicted(forKey: key)
            lock.unlock()
            _ = lookup.evicted
            if let hit = lookup.value {
                if includeSelectableSegments { _ = hit.segments }
                if includeHeadings { _ = hit.headings }
                return hit
            }

            let blocks = MorphMarkdownText.parse(markdown, skipDuplicateTitle: skipDuplicateTitle, preserveLineBreaks: preserveLineBreaks)
            let parsed = ParsedDocument(cacheKey: key, blocks: blocks, preserveLineBreaks: preserveLineBreaks)
            if includeSelectableSegments { _ = parsed.segments }
            if includeHeadings { _ = parsed.headings }
            lock.lock()
            let existing = docsCache.valueWithEvicted(forKey: key)
            if let winner = existing.value {
                lock.unlock()
                _ = existing.evicted
                return winner
            }
            let evicted = docsCache.insert(parsed, forKey: key)
            lock.unlock()
            _ = (existing.evicted, evicted)
            return parsed
        }

        func blocks(for markdown: String, skipDuplicateTitle: String?, preserveLineBreaks: Bool, cache: Bool = true) -> [Block] {
            parsed(
                for: markdown,
                skipDuplicateTitle: skipDuplicateTitle,
                preserveLineBreaks: preserveLineBreaks,
                cache: cache,
                includeSelectableSegments: false,
                includeHeadings: false
            ).blocks
        }

        func inlineRendered(_ raw: String, linkFiles: Bool, scale: AnymorphTypeScale, cache: Bool = true) -> RenderedInline? {
            let key = InlineCacheKey(rawKey: ByteExactKey(raw), linkFiles: linkFiles, scale: scale)
            if cache {
                lock.lock()
                let lookup = inlineCache.valueWithEvicted(forKey: key)
                lock.unlock()
                _ = lookup.evicted
                if let hit = lookup.value {
                    return hit
                }
            }
            guard var attributed = MorphMarkdownLayout.parseInlineAttributedString(raw) else {
                return nil
            }

            let codeSize = max((scale.size * 0.86).rounded(), 11.5)
            struct PillMeta {
                let range: Range<AttributedString.Index>
                let chipId: Int
                let trailingTrim: CGFloat
            }
            var pills: [PillMeta] = []
            var nextChipId = 1

            let openingBrackets: Set<Character> = ["(", "[", "{", "“", "‘"]
            let closingPunctuation: Set<Character> = [")", "]", "}", ",", ".", ":", ";", "!", "?", "”", "’"]

            let runSnapshots = attributed.runs.map { (range: $0.range, intent: $0.inlinePresentationIntent, link: $0.link) }
            for run in runSnapshots {
                let isCode = run.intent?.contains(.code) == true
                let isBold = run.intent?.contains(.stronglyEmphasized) == true
                let isItalic = run.intent?.contains(.emphasized) == true

                if isCode {
                    let text = String(attributed[run.range].characters)
                    let isFileRef: Bool
                    if linkFiles, run.link == nil,
                       let reference = MorphFileLink.reference(text),
                       let url = MorphFileLink.url(path: reference.path, line: reference.line) {
                        attributed[run.range].link = url
                        isFileRef = true
                    } else if let existingLink = run.link, MorphFileLink.location(from: existingLink) != nil {
                        isFileRef = true
                    } else {
                        isFileRef = false
                    }

                    attributed[run.range].font = .system(
                        size: codeSize,
                        weight: isBold ? .semibold : .regular,
                        design: .monospaced
                    )

                    if isFileRef {
                        attributed[run.range].foregroundColor = AnymorphColor.fgLink
                        attributed[run.range].underlineStyle = nil
                    } else {
                        attributed[run.range].foregroundColor = isBold
                            ? AnymorphColor.fgPrimary
                            : AnymorphColor.fgPrimary.opacity(0.92)
                        // Add breathing room around the pill via kerning so copied text never gains stray spaces.
                        let chars = attributed.characters
                        if run.range.lowerBound > attributed.startIndex {
                            let prevIndex = chars.index(before: run.range.lowerBound)
                            let prevChar = chars[prevIndex]
                            let leadingKern: CGFloat
                            if prevChar.isWhitespace {
                                leadingKern = 1.5
                            } else if openingBrackets.contains(prevChar) {
                                leadingKern = 2.5
                            } else {
                                leadingKern = 3.5
                            }
                            attributed[prevIndex..<run.range.lowerBound].kern = leadingKern
                        }
                        var trailingTrim: CGFloat = 0
                        if run.range.upperBound > run.range.lowerBound {
                            let lastIndex = chars.index(before: run.range.upperBound)
                            if run.range.upperBound < attributed.endIndex {
                                let nextChar = chars[run.range.upperBound]
                                if nextChar.isWhitespace {
                                    attributed[lastIndex..<run.range.upperBound].kern = 2.5
                                    trailingTrim = 0
                                } else if closingPunctuation.contains(nextChar) {
                                    attributed[lastIndex..<run.range.upperBound].kern = 3.0
                                    trailingTrim = 0.5
                                } else {
                                    attributed[lastIndex..<run.range.upperBound].kern = 3.5
                                    trailingTrim = 1.0
                                }
                            } else {
                                attributed[lastIndex..<run.range.upperBound].kern = 2.5
                                trailingTrim = 0
                            }
                        }
                        pills.append(PillMeta(range: run.range, chipId: nextChipId, trailingTrim: trailingTrim))
                        nextChipId += 1
                    }
                } else {
                    if isBold {
                        // Strong emphasis stays at the heading weight (600) so bold body text never outweighs a heading.
                        let boldFont = AnymorphFonts.font(scale, weight: .strong)
                        attributed[run.range].font = isItalic ? boldFont.italic() : boldFont
                        attributed[run.range].foregroundColor = AnymorphColor.fgPrimary
                    } else if isItalic {
                        attributed[run.range].font = AnymorphFonts.font(scale, weight: .base).italic()
                    }
                    if let link = run.link {
                        attributed[run.range].foregroundColor = AnymorphColor.fgLink
                        if MorphFileLink.location(from: link) == nil {
                            attributed[run.range].underlineStyle = .single
                        }
                    }
                }
            }

            let rendered: RenderedInline
            if pills.isEmpty {
                rendered = RenderedInline(
                    fullAttributed: attributed,
                    segments: [InlineSegment(slice: attributed, pill: nil)],
                    hasPills: false
                )
            } else {
                var segments: [InlineSegment] = []
                var cursor = attributed.startIndex
                for pill in pills {
                    if cursor < pill.range.lowerBound {
                        segments.append(InlineSegment(
                            slice: AttributedString(attributed[cursor..<pill.range.lowerBound]),
                            pill: nil
                        ))
                    }
                    let chars = attributed.characters
                    let count = chars.distance(from: pill.range.lowerBound, to: pill.range.upperBound)
                    if count > 1 {
                        // Split off the final character so only the trailing slice carries `hasTrailingKern`.
                        // That keeps mid-token line wraps symmetrically padded on both wrapped lines.
                        let lastStart = chars.index(before: pill.range.upperBound)
                        segments.append(InlineSegment(
                            slice: AttributedString(attributed[pill.range.lowerBound..<lastStart]),
                            pill: MorphInlineCodePillAttribute(chipId: pill.chipId, hasTrailingKern: false, trailingTrim: 0)
                        ))
                        segments.append(InlineSegment(
                            slice: AttributedString(attributed[lastStart..<pill.range.upperBound]),
                            pill: MorphInlineCodePillAttribute(chipId: pill.chipId, hasTrailingKern: true, trailingTrim: pill.trailingTrim)
                        ))
                    } else {
                        segments.append(InlineSegment(
                            slice: AttributedString(attributed[pill.range]),
                            pill: MorphInlineCodePillAttribute(chipId: pill.chipId, hasTrailingKern: true, trailingTrim: pill.trailingTrim)
                        ))
                    }
                    cursor = pill.range.upperBound
                }
                if cursor < attributed.endIndex {
                    segments.append(InlineSegment(
                        slice: AttributedString(attributed[cursor..<attributed.endIndex]),
                        pill: nil
                    ))
                }
                rendered = RenderedInline(fullAttributed: attributed, segments: segments, hasPills: true)
            }

            if cache {
                lock.lock()
                let evicted = inlineCache.insert(rendered, forKey: key)
                lock.unlock()
                _ = evicted
            }
            return rendered
        }
    }

    nonisolated static func standaloneImage(_ trimmed: String) -> (alt: String, source: String)? {
        MorphMarkdownDocument.standaloneImage(trimmed)
    }

    private nonisolated static func splitEmbeddedImages(_ text: String) -> [MorphMarkdownEmbeddedSegment] {
        MorphMarkdownDocument.splitEmbeddedImages(text)
    }

    nonisolated static func startsBlock(_ trimmed: String) -> Bool {
        MorphMarkdownDocument.startsBlock(trimmed)
    }

    nonisolated static func parse(_ markdown: String, skipDuplicateTitle: String?, preserveLineBreaks: Bool) -> [Block] {
        MorphMarkdownDocument.parse(markdown, skipDuplicateTitle: skipDuplicateTitle, preserveLineBreaks: preserveLineBreaks)
    }

    nonisolated static func cachedBlocks(
        for markdown: String,
        skipDuplicateTitle: String?,
        preserveLineBreaks: Bool,
        cache: Bool = true
    ) -> [Block] {
        RenderCache.shared.blocks(
            for: markdown,
            skipDuplicateTitle: skipDuplicateTitle,
            preserveLineBreaks: preserveLineBreaks,
            cache: cache
        )
    }

    nonisolated static func containsInlineMarkdownSyntax(_ raw: String) -> Bool {
        MorphMarkdownDocument.containsInlineMarkdownSyntax(raw)
    }

    /// Prewarms block parsing, inline `AttributedString`s, and syntax-highlighted code blocks off `@MainActor`
    /// so switching to a cached or freshly loaded thread hits warm caches with zero synchronous parsing stalls.
    public nonisolated static func clearRenderCache() {
        RenderCache.shared.clear()
    }

    #if os(macOS)
    @MainActor private static var macMemoryPressureSource: (any DispatchSourceMemoryPressure)?

    @MainActor
    private static func installMacMemoryPressureMonitorIfNeeded() {
        guard macMemoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler {
            let isCritical = source.data.contains(.critical)
            MainActor.assumeIsolated {
                MorphMarkdownText.trimCachesIfNeeded(aggressive: isCritical)
            }
        }
        source.resume()
        macMemoryPressureSource = source
    }
    #endif

    /// Trims Markdown AST, inline, syntax, selectable text, inline image, and embedded snapshot caches
    /// under memory pressure or explicit trim requests.
    @MainActor
    public static func trimCachesIfNeeded(aggressive: Bool = false) {
        RenderCache.shared.trim(aggressive: aggressive)
        SyntaxHighlightCache.shared.trim(aggressive: aggressive)
        MorphSelectableMarkdownContent.trimCache(aggressive: aggressive)
        #if os(iOS)
        MorphCodeRenderContent.trimCache(aggressive: aggressive)
        #endif
        MorphInlineImageView.trimDecodedCache()
        MorphMathSnapshotRenderer.shared.trimCache(aggressive: aggressive)
        MorphMermaidSnapshotRenderer.shared.trimCache(aggressive: aggressive)
        MorphInlineHTMLHeightCache.shared.trim(aggressive: aggressive)
    }

    /// Returns cached extracted headings for a Markdown document without re-parsing blocks.
    public nonisolated static func cachedHeadings(
        for markdown: String,
        skipDuplicateTitle: String? = nil,
        preserveLineBreaks: Bool = false
    ) -> [MorphMarkdownHeading] {
        guard markdown.hasNonWhitespaceContent else { return [] }
        return RenderCache.shared.parsed(
            for: markdown,
            skipDuplicateTitle: skipDuplicateTitle,
            preserveLineBreaks: preserveLineBreaks,
            cache: true,
            includeSelectableSegments: false,
            includeHeadings: true
        ).headings
    }

    /// Prewarms selectable AppKit/UIKit `NSAttributedString` segments on `@MainActor` for a document whose AST
    /// is already cached so switching to it hits a warm attributed-string cache on frame 1.
    @MainActor
    public static func prewarmSelectableContent(
        markdown: String,
        scale: AnymorphTypeScale = .reading,
        skipDuplicateTitle: String? = nil,
        preserveLineBreaks: Bool = false,
        defaultColor: Color = AnymorphColor.fgReading,
        linkFiles: Bool = false,
        displayScale: CGFloat = 2,
        lazyBlocks: Bool = false
    ) {
        #if os(macOS)
        installMacMemoryPressureMonitorIfNeeded()
        #endif
        guard MorphSelectableMarkdown.isEnabled, markdown.hasNonWhitespaceContent else { return }
        let parsed = RenderCache.shared.parsed(
            for: markdown,
            skipDuplicateTitle: skipDuplicateTitle,
            preserveLineBreaks: preserveLineBreaks,
            cache: true,
            includeSelectableSegments: !lazyBlocks,
            includeHeadings: false
        )
        let segments = lazyBlocks ? parsed.lazySegments : parsed.segments
        for segment in segments {
            if case .text(let textBlocks) = segment.content {
                _ = MorphSelectableMarkdownContent.make(
                    documentKey: parsed.cacheKey,
                    segmentId: segment.id,
                    lazyChunked: lazyBlocks,
                    blocks: textBlocks,
                    scale: scale,
                    defaultColor: defaultColor,
                    preserveLineBreaks: preserveLineBreaks,
                    linkFiles: linkFiles,
                    displayScale: displayScale,
                    cache: true
                )
            }
        }
    }

    /// Cooperative async variant of `prewarmSelectableContent` that checks `Task.isCancelled` and yields between
    /// segments so background prewarming never stalls interactive scrolling or typing on `@MainActor`.
    @MainActor
    public static func prewarmSelectableContentCooperative(
        markdown: String,
        scale: AnymorphTypeScale = .reading,
        skipDuplicateTitle: String? = nil,
        preserveLineBreaks: Bool = false,
        defaultColor: Color = AnymorphColor.fgReading,
        linkFiles: Bool = false,
        displayScale: CGFloat = 2,
        lazyBlocks: Bool = false
    ) async {
        #if os(macOS)
        installMacMemoryPressureMonitorIfNeeded()
        #endif
        guard MorphSelectableMarkdown.isEnabled, !Task.isCancelled, markdown.hasNonWhitespaceContent else { return }
        let parsed = RenderCache.shared.parsed(
            for: markdown,
            skipDuplicateTitle: skipDuplicateTitle,
            preserveLineBreaks: preserveLineBreaks,
            cache: true,
            includeSelectableSegments: !lazyBlocks,
            includeHeadings: false
        )
        let segments = lazyBlocks ? parsed.lazySegments : parsed.segments
        for segment in segments {
            guard !Task.isCancelled else { return }
            #if os(macOS)
            if MorphMacLiveScrollCoordinator.isAnyConversationLiveScrolling {
                try? await Task.sleep(for: .milliseconds(32))
                guard !Task.isCancelled else { return }
            }
            #endif
            if case .text(let textBlocks) = segment.content {
                _ = MorphSelectableMarkdownContent.make(
                    documentKey: parsed.cacheKey,
                    segmentId: segment.id,
                    lazyChunked: lazyBlocks,
                    blocks: textBlocks,
                    scale: scale,
                    defaultColor: defaultColor,
                    preserveLineBreaks: preserveLineBreaks,
                    linkFiles: linkFiles,
                    displayScale: displayScale,
                    cache: true
                )
                await Task.yield()
            }
        }
    }

    public nonisolated static func prewarm(
        markdown: String,
        scale: AnymorphTypeScale = .reading,
        skipDuplicateTitle: String? = nil,
        preserveLineBreaks: Bool = false,
        linkFiles: Bool = true
    ) {
        guard markdown.hasNonWhitespaceContent else { return }
        let parsed = RenderCache.shared.parsed(
            for: markdown,
            skipDuplicateTitle: skipDuplicateTitle,
            preserveLineBreaks: preserveLineBreaks,
            cache: true,
            includeSelectableSegments: true,
            includeHeadings: false
        )
        let blocks = parsed.blocks
        for block in blocks {
            switch block {
            case .heading(_, let level, let text):
                let hScale = headingScale(for: level, baseScale: scale)
                if containsInlineMarkdownSyntax(text) {
                    _ = RenderCache.shared.inlineRendered(text, linkFiles: linkFiles, scale: hScale, cache: true)
                }
            case .bullet(_, _, let text), .task(_, _, _, let text), .numbered(_, _, _, let text), .paragraph(_, let text):
                if containsInlineMarkdownSyntax(text) {
                    _ = RenderCache.shared.inlineRendered(text, linkFiles: linkFiles, scale: scale, cache: true)
                }
            case .quote(_, let text):
                prewarm(markdown: text, scale: scale, preserveLineBreaks: preserveLineBreaks, linkFiles: linkFiles)
            case .code(_, let language, let text, let isClosed):
                if !isClosed || (!MorphMarkdownLayout.isMermaidLanguage(language) && !MorphMarkdownLayout.isMathLanguage(language)) {
                    let detected = MorphSyntaxHighlighter.detectLanguage(hint: language, filePath: nil)
                    #if os(iOS)
                    _ = SyntaxHighlightCache.shared.tokenizeWithMetrics(text, language: detected)
                    #else
                    _ = SyntaxHighlightCache.shared.renderedBlock(text, language: detected)
                    #endif
                }
            case .table(_, let headers, let rows):
                for cell in headers where containsInlineMarkdownSyntax(cell) {
                    _ = RenderCache.shared.inlineRendered(cell, linkFiles: linkFiles, scale: .footnote, cache: true)
                }
                for row in rows {
                    for cell in row where containsInlineMarkdownSyntax(cell) {
                        _ = RenderCache.shared.inlineRendered(cell, linkFiles: linkFiles, scale: .footnote, cache: true)
                    }
                }
            case .images, .rule, .math:
                break
            }
        }
    }

    /// Prewarms the visible tail of a thread's assistant messages (Markdown + mid-turn text + syntax highlighting) off `@MainActor`.
    public nonisolated static func prewarm(messages: [CodeMessage], tailLimit: Int = 24, linkFiles: Bool = true) {
        let tail = messages.suffix(tailLimit)
        for message in tail {
            guard message.role == "assistant" else { continue }
            if let blocks = message.blocks, !blocks.isEmpty {
                for block in blocks where block.kind == "text" || block.kind == "mid_turn" {
                    let body = block.content ?? ""
                    if body.hasNonWhitespaceContent {
                        prewarm(markdown: body, scale: .reading, preserveLineBreaks: false, linkFiles: linkFiles)
                    }
                }
            }
            guard message.content.hasNonWhitespaceContent else { continue }
            prewarm(markdown: message.content, scale: .reading, preserveLineBreaks: false, linkFiles: linkFiles)
        }
    }

    /// Prewarms selectable AppKit/UIKit `NSAttributedString` segments on `@MainActor` for the visible tail of a Code thread.
    @MainActor
    public static func prewarmSelectableContent(
        messages: [CodeMessage],
        tailLimit: Int = 12,
        linkFiles: Bool = true,
        displayScale: CGFloat = 2
    ) {
        guard MorphSelectableMarkdown.isEnabled else { return }
        for message in messages.suffix(tailLimit) {
            guard message.role == "assistant" else { continue }
            if let blocks = message.blocks, !blocks.isEmpty {
                for block in blocks where block.kind == "text" || block.kind == "mid_turn" {
                    let body = block.content ?? ""
                    if body.hasNonWhitespaceContent {
                        prewarmSelectableContent(
                            markdown: body,
                            scale: .reading,
                            preserveLineBreaks: false,
                            linkFiles: linkFiles,
                            displayScale: displayScale
                        )
                    }
                }
            }
            if message.content.hasNonWhitespaceContent {
                prewarmSelectableContent(
                    markdown: message.content,
                    scale: .reading,
                    preserveLineBreaks: false,
                    linkFiles: linkFiles,
                    displayScale: displayScale
                )
            }
        }
    }

    /// Cooperative async variant of `prewarmSelectableContent(messages:...)` yielding between messages/segments.
    @MainActor
    public static func prewarmSelectableContentCooperative(
        messages: [CodeMessage],
        tailLimit: Int = 12,
        linkFiles: Bool = true,
        displayScale: CGFloat = 2
    ) async {
        guard MorphSelectableMarkdown.isEnabled else { return }
        for message in messages.suffix(tailLimit) {
            guard !Task.isCancelled else { return }
            guard message.role == "assistant" else { continue }
            if let blocks = message.blocks, !blocks.isEmpty {
                for block in blocks where block.kind == "text" || block.kind == "mid_turn" {
                    guard !Task.isCancelled else { return }
                    let body = block.content ?? ""
                    if body.hasNonWhitespaceContent {
                        await prewarmSelectableContentCooperative(
                            markdown: body,
                            scale: .reading,
                            preserveLineBreaks: false,
                            linkFiles: linkFiles,
                            displayScale: displayScale
                        )
                    }
                }
            }
            guard !Task.isCancelled else { return }
            if message.content.hasNonWhitespaceContent {
                await prewarmSelectableContentCooperative(
                    markdown: message.content,
                    scale: .reading,
                    preserveLineBreaks: false,
                    linkFiles: linkFiles,
                    displayScale: displayScale
                )
            }
        }
    }

    @ViewBuilder
    private func inlineText(
        _ raw: String,
        scale targetScale: AnymorphTypeScale? = nil,
        weight: AnymorphFontWeight = .base,
        color: Color = AnymorphColor.fgReading,
        findRanges: [CodeFindRange] = []
    ) -> some View {
        Self.inlineView(
            raw,
            scale: targetScale ?? scale,
            weight: weight,
            color: color,
            linkFiles: openFileLocation != nil,
            cache: cacheParse,
            findRanges: findRanges
        )
    }

    /// One run of inline Markdown as a single `Text`, with code spans drawn as pills behind the glyphs.
    @ViewBuilder
    fileprivate static func inlineView(
        _ raw: String,
        scale: AnymorphTypeScale,
        weight: AnymorphFontWeight,
        color: Color,
        linkFiles: Bool,
        cache: Bool,
        findRanges: [CodeFindRange] = []
    ) -> some View {
        if !containsInlineMarkdownSyntax(raw) {
            if findRanges.isEmpty {
                Text(raw)
                    .anymorphText(scale, weight: weight, color: color)
            } else {
                Text(MorphFindTextHighlight.highlighted(raw, ranges: findRanges))
                    .anymorphText(scale, weight: weight, color: color)
            }
        } else if let rendered = RenderCache.shared.inlineRendered(
            raw,
            linkFiles: linkFiles,
            scale: scale,
            cache: cache
        ) {
            // Keep the selectable foreground a single `Text(AttributedString)` without custom `TextAttribute`s or
            // `Text + Text` concatenation so SwiftUI text selection copies reliably on iOS and macOS.
            let foregroundAttributed = findRanges.isEmpty
                ? rendered.fullAttributed
                : MorphFindTextHighlight.apply(to: rendered.fullAttributed, ranges: findRanges)
            let foregroundText = Text(foregroundAttributed)
                .anymorphText(scale, weight: weight, color: color)
            if rendered.hasPills {
                let pillBackground: Text = rendered.segments.reduce(Text("")) { partial, seg in
                    let piece = seg.pill.map { Text(seg.slice).customAttribute($0) } ?? Text(seg.slice)
                    return partial + piece
                }
                foregroundText
                    .background {
                        pillBackground
                            .anymorphText(scale, weight: weight, color: color)
                            .textSelection(.disabled)
                            .textRenderer(
                                MorphMarkdownPillBackgroundRenderer(
                                    fillColor: AnymorphColor.bgInlineCode,
                                    strokeColor: AnymorphColor.strokeInlineCode
                                )
                            )
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
            } else {
                foregroundText
            }
        } else if findRanges.isEmpty {
            Text(raw)
                .anymorphText(scale, weight: weight, color: color)
        } else {
            Text(MorphFindTextHighlight.highlighted(raw, ranges: findRanges))
                .anymorphText(scale, weight: weight, color: color)
        }
    }

    nonisolated static func cellHasImage(_ text: String) -> Bool {
        MorphMarkdownDocument.cellHasImage(text)
    }

    private func resolvedImageSourceAndSize(_ rawSource: String) -> (source: String, knownSize: CGSize?) {
        guard let hint = imageHints[rawSource] else {
            return (rawSource, nil)
        }
        let resolvedSource = hint.preferredSource ?? rawSource
        let knownSize: CGSize?
        if let w = hint.pixelWidth, let h = hint.pixelHeight, w > 0, h > 0 {
            knownSize = CGSize(width: CGFloat(w), height: CGFloat(h))
        } else {
            knownSize = nil
        }
        return (resolvedSource, knownSize)
    }

    private func inlineImageTapHandler(for resolvedSource: String) -> ((String, Data) -> Void)? {
        if let onTapImageSource {
            return { title, data in onTapImageSource(title, data, resolvedSource) }
        }
        return onTapImage
    }

    /// A list item's body: plain inline text when there are no images, or interleaved text and inline images.
    @ViewBuilder
    private func listItemContent(_ text: String, blockId: Int, color: Color) -> some View {
        if Self.cellHasImage(text) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(Self.splitEmbeddedImages(text).enumerated()), id: \.offset) { segIdx, segment in
                    if segment.isImage {
                        let resolved = resolvedImageSourceAndSize(segment.value)
                        MorphInlineImageView(
                            source: resolved.source,
                            alt: segment.alt,
                            maxHeight: Self.groupedImageMaxHeight,
                            knownSize: resolved.knownSize,
                            loader: imageLoader,
                            onTap: inlineImageTapHandler(for: resolved.source)
                        )
                    } else {
                        let ranges = findState?.imageListItemRanges(blockId: blockId, textSegmentIndex: segIdx, quoteScope: quoteScope) ?? []
                        inlineText(segment.value, color: color, findRanges: ranges)
                            .fixedSize(horizontal: false, vertical: true)
                            .background {
                                if ranges.contains(where: \.isActive), let state = findState {
                                    MorphFindScrollProbe(focusToken: state.focusToken, alwaysCenter: state.alwaysCenter)
                                }
                            }
                    }
                }
            }
        } else {
            let ranges = proseLeafRanges(blockId: blockId)
            inlineText(text, color: color, findRanges: ranges)
                .fixedSize(horizontal: false, vertical: true)
                .background {
                    if ranges.contains(where: \.isActive), let state = findState {
                        MorphFindScrollProbe(focusToken: state.focusToken, alwaysCenter: state.alwaysCenter)
                    }
                }
        }
    }

    /// A table cell: its words, and any pictures in it as pictures.
    @ViewBuilder
    private func tableCell(_ text: String, blockId: Int, row: Int, column: Int, isHeader: Bool) -> some View {
        let weight: AnymorphFontWeight = isHeader ? .strong : .base
        let color = isHeader ? AnymorphColor.fgPrimary : AnymorphColor.fgReading
        if Self.cellHasImage(text) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(Self.splitEmbeddedImages(text).enumerated()), id: \.offset) { segIdx, segment in
                    if segment.isImage {
                        let resolved = resolvedImageSourceAndSize(segment.value)
                        MorphInlineImageView(
                            source: resolved.source,
                            alt: segment.alt,
                            maxHeight: Self.groupedImageMaxHeight,
                            knownSize: resolved.knownSize,
                            loader: imageLoader,
                            onTap: inlineImageTapHandler(for: resolved.source)
                        )
                    } else {
                        let ranges = findState?.tableCellRanges(
                            blockId: blockId,
                            row: row,
                            column: column,
                            textSegmentIndex: segIdx,
                            quoteScope: quoteScope
                        ) ?? []
                        inlineText(segment.value, scale: .footnote, weight: weight, color: color, findRanges: ranges)
                            .background {
                                if ranges.contains(where: \.isActive), let state = findState {
                                    MorphFindScrollProbe(focusToken: state.focusToken, alwaysCenter: state.alwaysCenter)
                                }
                            }
                    }
                }
            }
        } else {
            let ranges = findState?.tableCellRanges(
                blockId: blockId,
                row: row,
                column: column,
                textSegmentIndex: 0,
                quoteScope: quoteScope
            ) ?? []
            inlineText(text, scale: .footnote, weight: weight, color: color, findRanges: ranges)
                .background {
                    if ranges.contains(where: \.isActive), let state = findState {
                        MorphFindScrollProbe(focusToken: state.focusToken, alwaysCenter: state.alwaysCenter)
                    }
                }
        }
    }

    private func proseLeafRanges(blockId: Int) -> [CodeFindRange] {
        guard let findState else { return [] }
        if quoteScope.isEmpty {
            return findState.proseLeafRanges(blockId: blockId, leafPath: [blockId], quoteScope: [])
        }
        // Matches inside a prose-only quote were collected under the top-level quote block ID with nested leafPath,
        // while matches inside a non-prose quote live under `quoteScope`.
        let scoped = findState.proseLeafRanges(blockId: blockId, leafPath: [blockId], quoteScope: quoteScope)
        if !scoped.isEmpty {
            return scoped
        }
        if let rootBlockId = quoteScope.first {
            return findState.proseLeafRanges(blockId: rootBlockId, leafPath: quoteScope + [blockId], quoteScope: [])
        }
        return []
    }

    private func leafAnchorId(blockId: Int) -> String? {
        guard let findMessageId else { return nil }
        if quoteScope.isEmpty {
            return CodeThreadFindAnchor.markdownLeaf(messageId: findMessageId, quoteScope: [], blockId: blockId, leafPath: [blockId])
        }
        return CodeThreadFindAnchor.markdownLeaf(messageId: findMessageId, quoteScope: quoteScope, blockId: blockId, leafPath: [blockId])
    }

    /// Constant `OpenURLAction` used when no file-reader action is attached: still discards
    /// unopenable file links and schemeless URLs so macOS Finder `-50` never triggers.
    fileprivate static let discardingFileLinksOpenURL = OpenURLAction { url in
        MainActor.assumeIsolated {
            switch MorphFileLink.resolveLink(url, canOpenSpace: false, canOpenFile: false) {
            case .space, .file, .discard:
                return .discarded
            case .system:
                return .systemAction
            }
        }
    }

    /// Sends file links to Morph's reader and falls back to the system handler for web links without
    /// subscribing every Markdown block to `@Environment(\.openURL)`.
    fileprivate static func makeFileAwareOpenURL(
        _ openFile: MorphOpenFileLocationAction?
    ) -> OpenURLAction {
        guard let openFile else {
            return discardingFileLinksOpenURL
        }
        return OpenURLAction { url in
            MainActor.assumeIsolated {
                switch MorphFileLink.resolveLink(url, canOpenSpace: false, canOpenFile: true) {
                case .file(let path, let line):
                    openFile(path: path, line: line)
                    return .handled
                case .space, .discard:
                    return .discarded
                case .system:
                    return .systemAction
                }
            }
        }
    }

    nonisolated static func headingScale(for level: Int, baseScale: AnymorphTypeScale) -> AnymorphTypeScale {
        switch level {
        case 1: return .headline
        case 2: return .subhead
        case 3: return .body
        default: return baseScale
        }
    }

    private func headingScale(for level: Int) -> AnymorphTypeScale {
        Self.headingScale(for: level, baseScale: scale)
    }

    private nonisolated static func tableContainsImages(headers: [String], rows: [[String]]) -> Bool {
        if headers.contains(where: Self.cellHasImage) {
            return true
        }
        for row in rows {
            if row.contains(where: Self.cellHasImage) {
                return true
            }
        }
        return false
    }

    public var body: some View {
        let parsed = RenderCache.shared.parsed(
            for: markdown,
            skipDuplicateTitle: skipDuplicateTitle,
            preserveLineBreaks: preserveLineBreaks,
            cache: cacheParse,
            includeSelectableSegments: false,
            includeHeadings: false
        )
        Group {
            if selectableText && MorphSelectableMarkdown.isEnabled {
                // No `.textSelection` around the native text views: SwiftUI's text selection takes the drag, so a press
                // reaches the text view but the drag never extends its selection. SwiftUI blocks between them turn it
                // on for themselves.
                if lazyBlocks {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        selectableBlocks(parsed.lazySegments, documentKey: parsed.cacheKey, lazyChunked: true)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        selectableBlocks(parsed.segments, documentKey: parsed.cacheKey, lazyChunked: false)
                    }
                }
            } else {
                Group {
                    if lazyBlocks {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            separateBlocks(parsed.blocks)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            separateBlocks(parsed.blocks)
                        }
                    }
                }
                #if os(macOS)
                .textSelection(.enabled)
                #endif
            }
        }
        .tint(AnymorphColor.fgLink)
        .modifier(MorphFileAwareOpenURLModifier(openFileLocation: openFileLocation))
    }

    /// Every block as its own SwiftUI view, so a selection never leaves the block it starts in.
    @ViewBuilder
    private func separateBlocks(_ blocks: [Block]) -> some View {
        ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
            let prevKind = index > 0 ? blocks[index - 1].layoutKind : nil
            let topGap = CGFloat(MorphMarkdownLayout.topSpacing(previous: prevKind, current: block.layoutKind))
            #if os(iOS)
            selectableBlockView(block)
                .padding(.top, topGap)
            #else
            blockView(block)
                .padding(.top, topGap)
            #endif
        }
    }

    /// Runs of prose as one selectable AppKit/UIKit text view each; code blocks, tables and images between them.
    @ViewBuilder
    private func selectableBlocks(
        _ segments: [MorphMarkdownSelectableSegment],
        documentKey: MorphMarkdownDocumentCacheKey,
        lazyChunked: Bool
    ) -> some View {
        let linkFiles = openFileLocation != nil
        ForEach(segments) { segment in
            Group {
                switch segment.content {
                case .text(let textBlocks):
                    let ranges = findState?.proseSegmentRanges(segmentId: segment.id, quoteScope: quoteScope) ?? []
                    let quoteRange = quoteJumpTarget?.proseRange(
                        for: quoteJumpContainer,
                        quoteScope: quoteScope,
                        segmentId: segment.id
                    )
                    let content = MorphSelectableMarkdownContent.make(
                        documentKey: documentKey,
                        segmentId: segment.id,
                        lazyChunked: lazyChunked,
                        blocks: textBlocks,
                        scale: scale,
                        defaultColor: defaultColor,
                        preserveLineBreaks: preserveLineBreaks,
                        linkFiles: linkFiles,
                        displayScale: displayScale,
                        cache: cacheParse
                    )
                    let targetHeadingBlockId: Int? = {
                        guard let target = headingScrollTarget,
                              content.headingRangesByBlockId[target.blockId] != nil else { return nil }
                        return target.blockId
                    }()
                    let proseView = MorphSelectableMarkdownTextView(
                        content: content,
                        openFileLocation: openFileLocation,
                        segmentId: segment.id,
                        findRanges: ranges,
                        findFocusToken: ranges.contains(where: \.isActive) ? (findState?.focusToken ?? 0) : 0,
                        findAlwaysCenter: findState?.alwaysCenter ?? true,
                        quoteJumpRange: quoteRange,
                        quoteJumpSeq: quoteRange != nil ? (quoteJumpTarget?.seq ?? 0) : 0,
                        headingScrollBlockId: targetHeadingBlockId,
                        headingScrollSeq: targetHeadingBlockId != nil ? (headingScrollTarget?.seq ?? 0) : 0,
                        headingScrollTopInset: headingScrollTarget?.topInset ?? 0
                    )
                    anchored(
                        proseView,
                        id: findMessageId.map {
                            CodeThreadFindAnchor.proseSegment(messageId: $0, quoteScope: quoteScope, segmentId: segment.id)
                        }
                    )
                case .block(let block):
                    selectableBlockView(block)
                }
            }
            .padding(.top, CGFloat(segment.topGap))
        }
    }

    @ViewBuilder
    private func selectableBlockView(_ block: Block) -> some View {
        #if os(iOS)
        switch block {
        case .code:
            anchored(
                blockView(block),
                id: findMessageId.map {
                    CodeThreadFindAnchor.markdownBlock(messageId: $0, quoteScope: quoteScope, blockId: block.id)
                }
            )
        case .quote:
            blockView(block)
        default:
            blockView(block)
                .textSelection(.enabled)
        }
        #else
        if case .quote = block {
            blockView(block)
        } else {
            blockView(block)
                .textSelection(.enabled)
        }
        #endif
    }

    @ViewBuilder
    private func blockView(_ block: Block) -> some View {
        switch block {
        case .heading(let id, let level, let text):
            let color = level >= 6 ? AnymorphColor.fgSecondary : AnymorphColor.fgPrimary
            let ranges = proseLeafRanges(blockId: id)
            anchored(
                inlineText(text, scale: headingScale(for: level), weight: .strong, color: color, findRanges: ranges)
                    .fixedSize(horizontal: false, vertical: true)
                    .background {
                        if ranges.contains(where: \.isActive), let state = findState {
                            MorphFindScrollProbe(focusToken: state.focusToken, alwaysCenter: state.alwaysCenter)
                        }
                    },
                id: leafAnchorId(blockId: id)
            )
        case .bullet(let id, let depth, let text):
            let marker = depth == 0 ? "•" : (depth == 1 ? "◦" : "–")
            let markerColor = depth == 0 ? AnymorphColor.fgSecondary : AnymorphColor.fgTertiary
            anchored(
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(marker)
                        .anymorphText(scale, color: markerColor)
                        .frame(minWidth: 10, alignment: .center)
                    listItemContent(text, blockId: id, color: defaultColor)
                }
                .padding(.leading, CGFloat(4 + min(depth, 4) * 18)),
                id: Self.cellHasImage(text)
                    ? findMessageId.map { CodeThreadFindAnchor.markdownBlock(messageId: $0, quoteScope: quoteScope, blockId: id) }
                    : leafAnchorId(blockId: id)
            )
        case .task(let id, let depth, let checked, let text):
            anchored(
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: checked ? "checkmark.square.fill" : "square")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(checked ? AnymorphColor.fgPrimary : AnymorphColor.fgSecondary)
                    listItemContent(text, blockId: id, color: checked ? AnymorphColor.fgSecondary : defaultColor)
                }
                .padding(.leading, CGFloat(4 + min(depth, 4) * 18)),
                id: Self.cellHasImage(text)
                    ? findMessageId.map { CodeThreadFindAnchor.markdownBlock(messageId: $0, quoteScope: quoteScope, blockId: id) }
                    : leafAnchorId(blockId: id)
            )
        case .numbered(let id, let depth, let marker, let text):
            anchored(
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(marker)
                        .anymorphText(scale, color: AnymorphColor.fgSecondary, tabular: true)
                        .frame(minWidth: 18, alignment: .trailing)
                    listItemContent(text, blockId: id, color: defaultColor)
                }
                .padding(.leading, CGFloat(2 + min(depth, 4) * 18)),
                id: Self.cellHasImage(text)
                    ? findMessageId.map { CodeThreadFindAnchor.markdownBlock(messageId: $0, quoteScope: quoteScope, blockId: id) }
                    : leafAnchorId(blockId: id)
            )
        case .quote(let id, let text):
            MorphMarkdownText(
                text,
                scale: scale,
                skipDuplicateTitle: nil,
                preserveLineBreaks: preserveLineBreaks,
                cacheParse: cacheParse,
                defaultColor: AnymorphColor.fgSecondary,
                imageLoader: imageLoader,
                imageHints: imageHints,
                onTapImage: onTapImage,
                onTapImageSource: onTapImageSource,
                selectableText: selectableText,
                findMessageId: findMessageId,
                findState: findState,
                quoteJumpContainer: quoteJumpContainer,
                quoteJumpTarget: quoteJumpTarget,
                quoteScope: quoteScope + [id]
            )
            .equatable()
            .padding(.leading, 12)
            .overlay(alignment: .leading) {
                Rectangle().fill(AnymorphColor.strokeBase).frame(width: 2)
            }
        case .code(let id, let language, let text, let isClosed):
            if isClosed,
               MorphMarkdownLayout.isMermaidLanguage(language),
               text.hasNonWhitespaceContent {
                MorphInlineMermaidCardView(source: text, cacheHighlight: cacheParse)
                    .equatable()
            } else if isClosed,
                      MorphMarkdownLayout.isMathLanguage(language),
                      text.hasNonWhitespaceContent {
                MorphInlineMathBlockView(source: text, scale: scale, isClosed: true, cacheHighlight: cacheParse)
                    .equatable()
            } else if isClosed, let url = MorphLinkDetection.standaloneWebURL(inCodeBlock: text, language: language) {
                MorphMarkdownLinkCard(url: url)
            } else {
                MorphMarkdownCodeBlock(
                    language: language,
                    text: text,
                    cacheHighlight: cacheParse,
                    findMessageId: findMessageId,
                    quoteScope: quoteScope,
                    blockId: id,
                    findState: findState
                )
            }
        case .math(_, let text, let isClosed):
            MorphInlineMathBlockView(source: text, scale: scale, isClosed: isClosed, cacheHighlight: cacheParse)
                .equatable()
        case .images(_, let items):
            MorphFlowLayout(spacing: 8, lineSpacing: 10) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    let resolved = resolvedImageSourceAndSize(item.source)
                    MorphInlineImageView(
                        source: resolved.source,
                        alt: item.alt,
                        maxHeight: items.count > 1 ? Self.groupedImageMaxHeight : Self.singleImageMaxHeight,
                        knownSize: resolved.knownSize,
                        loader: imageLoader,
                        onTap: inlineImageTapHandler(for: resolved.source)
                    )
                }
            }
        case .rule:
            AnymorphDivider().padding(.vertical, 2)
        case .paragraph(let id, let text):
            let isLead = MorphMarkdownLayout.isStandaloneEmphasisParagraph(text)
            let ranges = proseLeafRanges(blockId: id)
            anchored(
                inlineText(text, color: isLead ? AnymorphColor.fgPrimary : defaultColor, findRanges: ranges)
                    .fixedSize(horizontal: false, vertical: true)
                    .background {
                        if ranges.contains(where: \.isActive), let state = findState {
                            MorphFindScrollProbe(focusToken: state.focusToken, alwaysCenter: state.alwaysCenter)
                        }
                    },
                id: leafAnchorId(blockId: id)
            )
        case .table(let id, let headers, let rows):
            MorphMarkdownTableView(
                headers: headers,
                rows: rows,
                hasImages: Self.tableContainsImages(headers: headers, rows: rows),
                findMessageId: findMessageId,
                quoteScope: quoteScope,
                blockId: id,
                findState: findState,
                linkFiles: openFileLocation != nil,
                cacheParse: cacheParse,
                imageHints: imageHints,
                cell: { text, row, column, isHeader in
                    tableCell(text, blockId: id, row: row, column: column, isHeader: isHeader)
                }
            )
            .equatable()
        }
    }

    @ViewBuilder
    private func anchored<V: View>(_ view: V, id: String?) -> some View {
        #if os(iOS)
        if let id {
            view.id(id)
        } else {
            view
        }
        #else
        view
        #endif
    }
}

struct MorphFileAwareOpenURLModifier: ViewModifier {
    let openFileLocation: MorphOpenFileLocationAction?

    func body(content: Content) -> some View {
        content.environment(
            \.openURL,
            MorphMarkdownText.makeFileAwareOpenURL(openFileLocation)
        )
    }
}

/// Inline Markdown for a label (code spans as pills, bold, italic, links) in the label's own scale, weight and ink.
/// For short copy such as a question or an option, where `MorphMarkdownText`'s blocks and reading weight do not fit.
/// Selection stays the caller's choice, since a label inside a button should not take the drag.
public struct MorphInlineMarkdownText: View {
    public let markdown: String
    public var scale: AnymorphTypeScale
    public var weight: AnymorphFontWeight
    public var color: Color
    @Environment(\.morphOpenFileLocation) private var openFileLocation

    public init(
        _ markdown: String,
        scale: AnymorphTypeScale = .reading,
        weight: AnymorphFontWeight = .base,
        color: Color = AnymorphColor.fgReading
    ) {
        self.markdown = markdown
        self.scale = scale
        self.weight = weight
        self.color = color
    }

    public var body: some View {
        MorphMarkdownText.inlineView(
            markdown,
            scale: scale,
            weight: weight,
            color: color,
            linkFiles: openFileLocation != nil,
            cache: true
        )
        .tint(AnymorphColor.fgLink)
        .modifier(MorphFileAwareOpenURLModifier(openFileLocation: openFileLocation))
    }
}

private enum MorphMarkdownTableLayoutMode: Equatable {
    case stacked
    case horizontalScroll
    case fit
}

/// Full-width Markdown table backed by `Grid`. Fills the conversation width directly when columns fit (avoiding
/// horizontal `ScrollView` height clipping and dead trailing space), and switches to horizontal scrolling only when
/// the column count exceeds the available width. Tracks only the discrete layout mode seeded from the default
/// conversation width so cold-opening a thread renders tables in a single layout pass without width-0 height jumps.
private struct MorphMarkdownTableView<Cell: View>: View, Equatable {
    let headers: [String]
    let rows: [[String]]
    /// Whether a cell holds a picture, which turns the rows into cards where columns would squeeze it.
    let hasImages: Bool
    let findMessageId: String?
    let quoteScope: [Int]
    let blockId: Int
    let findState: CodeMessageFindState?
    let linkFiles: Bool
    let cacheParse: Bool
    let imageHints: [String: CodeTurnImageSupport.MarkdownImageHint]
    @ViewBuilder let cell: (_ text: String, _ row: Int, _ column: Int, _ isHeader: Bool) -> Cell
    @State private var layoutMode: MorphMarkdownTableLayoutMode

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.hasImages == rhs.hasImages
            && lhs.blockId == rhs.blockId
            && lhs.linkFiles == rhs.linkFiles
            && lhs.cacheParse == rhs.cacheParse
            && lhs.findMessageId == rhs.findMessageId
            && lhs.quoteScope == rhs.quoteScope
            && lhs.findState == rhs.findState
            && lhs.imageHints == rhs.imageHints
            && Self.stringArrayByteEqual(lhs.headers, rhs.headers)
            && Self.stringMatrixByteEqual(lhs.rows, rhs.rows)
    }

    private nonisolated static func stringArrayByteEqual(_ a: [String], _ b: [String]) -> Bool {
        guard a.count == b.count else { return false }
        for idx in 0..<a.count {
            if !a[idx].isByteEqual(to: b[idx]) { return false }
        }
        return true
    }

    private nonisolated static func stringMatrixByteEqual(_ a: [[String]], _ b: [[String]]) -> Bool {
        guard a.count == b.count else { return false }
        for idx in 0..<a.count {
            if !stringArrayByteEqual(a[idx], b[idx]) { return false }
        }
        return true
    }

    init(
        headers: [String],
        rows: [[String]],
        hasImages: Bool,
        findMessageId: String? = nil,
        quoteScope: [Int] = [],
        blockId: Int = 0,
        findState: CodeMessageFindState? = nil,
        linkFiles: Bool = false,
        cacheParse: Bool = true,
        imageHints: [String: CodeTurnImageSupport.MarkdownImageHint] = [:],
        @ViewBuilder cell: @escaping (_ text: String, _ row: Int, _ column: Int, _ isHeader: Bool) -> Cell
    ) {
        self.headers = headers
        self.rows = rows
        self.hasImages = hasImages
        self.findMessageId = findMessageId
        self.quoteScope = quoteScope
        self.blockId = blockId
        self.findState = findState
        self.linkFiles = linkFiles
        self.cacheParse = cacheParse
        self.imageHints = imageHints
        self.cell = cell
        let colCount = max(headers.count, rows.map(\.count).max() ?? 1)
        #if os(macOS)
        let defaultWidth: Double = 704
        #else
        let defaultWidth: Double = 360
        #endif
        self._layoutMode = State(initialValue: Self.resolveLayoutMode(
            columnCount: colCount,
            hasImages: hasImages,
            availableWidth: defaultWidth
        ))
    }

    private var columnCount: Int {
        max(headers.count, rows.map(\.count).max() ?? 1)
    }

    private var minTotalWidth: CGFloat {
        CGFloat(MorphMarkdownLayout.tableMinimumWidth(columnCount: columnCount))
    }

    private nonisolated static func resolveLayoutMode(
        columnCount: Int,
        hasImages: Bool,
        availableWidth: Double
    ) -> MorphMarkdownTableLayoutMode {
        guard availableWidth > 0 else { return .fit }
        if MorphMarkdownLayout.tableStacksRows(columnCount: columnCount, hasImages: hasImages, availableWidth: availableWidth) {
            return .stacked
        }
        if MorphMarkdownLayout.tableNeedsHorizontalScroll(columnCount: columnCount, availableWidth: availableWidth) {
            return .horizontalScroll
        }
        return .fit
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
        let cols = columnCount
        Group {
            switch layoutMode {
            case .stacked:
                stackedRows
            case .horizontalScroll:
                #if os(macOS)
                MorphMacHorizontalScrollView(showsIndicators: true) {
                    tableGrid
                        .frame(width: minTotalWidth)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .tint(AnymorphColor.fgLink)
                }
                #else
                ScrollView(.horizontal, showsIndicators: true) {
                    tableGrid
                        .frame(width: minTotalWidth)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                #endif
            case .fit:
                tableGrid
                    .frame(maxWidth: .infinity)
            }
        }
        .background(AnymorphColor.bgBase)
        .clipShape(shape)
        .overlay(shape.strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
        .onGeometryChange(for: MorphMarkdownTableLayoutMode.self) { proxy in
            Self.resolveLayoutMode(columnCount: cols, hasImages: hasImages, availableWidth: Double(proxy.size.width))
        } action: { nextMode in
            if nextMode != layoutMode {
                layoutMode = nextMode
            }
        }
    }

    /// Each row as a card, one under the other: a first cell of words titles the row, and every other cell sits
    /// under its column's header at the full width, so a picture stays readable on a phone.
    private var stackedRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                if index > 0 {
                    AnymorphDivider()
                }
                let card = VStack(alignment: .leading, spacing: 12) {
                    ForEach(0..<columnCount, id: \.self) { col in
                        let text = col < row.count ? row[col] : ""
                        let header = col < headers.count ? headers[col] : ""
                        if col == 0, !text.isEmpty, !MorphMarkdownText.cellHasImage(text) {
                            cell(text, index, col, true)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if !text.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                if !header.isEmpty {
                                    Text(header)
                                        .anymorphText(.caption, weight: .strong, color: AnymorphColor.fgSecondary)
                                }
                                cell(text, index, col, false)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                #if os(iOS)
                if let findMessageId {
                    card.id(CodeThreadFindAnchor.tableRow(messageId: findMessageId, quoteScope: quoteScope, blockId: blockId, row: index))
                } else {
                    card
                }
                #else
                card
                #endif
            }
        }
    }

    private var tableGrid: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            let headerRow = GridRow {
                ForEach(0..<columnCount, id: \.self) { col in
                    let text = col < headers.count ? headers[col] : ""
                    cell(text, -1, col, true)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }
            }
            .background(AnymorphColor.bgSubtle)
            #if os(iOS)
            if let findMessageId {
                headerRow.id(CodeThreadFindAnchor.tableRow(messageId: findMessageId, quoteScope: quoteScope, blockId: blockId, row: -1))
            } else {
                headerRow
            }
            #else
            headerRow
            #endif

            ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                AnymorphDivider()
                    .gridCellUnsizedAxes(.horizontal)
                let dataRow = GridRow {
                    ForEach(0..<columnCount, id: \.self) { col in
                        let text = col < row.count ? row[col] : ""
                        cell(text, rowIdx, col, false)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                    }
                }
                #if os(iOS)
                if let findMessageId {
                    dataRow.id(CodeThreadFindAnchor.tableRow(messageId: findMessageId, quoteScope: quoteScope, blockId: blockId, row: rowIdx))
                } else {
                    dataRow
                }
                #else
                dataRow
                #endif
            }
        }
    }
}

/// Bounded cache for code block line-number gutter strings (`"1\n2\n..."`) keyed by line count.
private final class MorphCodeGutterCache: @unchecked Sendable {
    static let shared = MorphCodeGutterCache()
    private let lock = NSLock()
    private var cache = MorphBoundedCache<Int, String>(maxEntries: 256)

    func lineNumbersString(count: Int) -> String {
        guard count > 0 else { return "" }
        lock.lock()
        let lookup = cache.valueWithEvicted(forKey: count)
        lock.unlock()
        _ = lookup.evicted
        if let hit = lookup.value {
            return hit
        }
        var built = ""
        built.reserveCapacity(count * 4)
        for line in 1...count {
            if line > 1 {
                built.append("\n")
            }
            built.append(String(line))
        }
        if count <= 4096 {
            lock.lock()
            let evicted = cache.insert(built, forKey: count)
            lock.unlock()
            _ = evicted
        }
        return built
    }
}

/// Syntax-highlighted lines of code with an optional line-number gutter. Lines either wrap or keep their width for
/// a sideways scroll; each line carries its 1-based number as its id so a reader can scroll to it.
struct MorphCodeLines: View {
    let lines: [[SyntaxToken]]
    var showsLineNumbers = true
    var wraps = false
    /// The line to mark, 1-based.
    var highlightedLine: Int? = nil
    /// Tints added, removed and hunk-header lines, for diffs.
    var tintsDiffLines = false
    /// Builds rows as they scroll into view, for whole files.
    var lazy = false
    /// The narrowest a row is drawn, so a marked line spans the reader when lines scroll sideways.
    var minRowWidth: CGFloat? = nil
    var fontSize: CGFloat = 12
    /// Prebuilt multi-line syntax-highlighted string for non-wrapping, non-diff code blocks (collapses N line
    /// `HStack`s into a single 2-`Text` layout).
    var precomputedAttributed: AttributedString? = nil
    /// Optional per-line Find highlight lookup (1-based line number) used only when this code block has matches.
    var findLineRanges: ((Int) -> [CodeFindRange])? = nil
    var findFocusToken: Int = 0
    var findAlwaysCenter: Bool = true
    var findAnchorBuilder: ((Int) -> String)? = nil

    var body: some View {
        if !lazy && !wraps && highlightedLine == nil && !tintsDiffLines && findLineRanges == nil,
           let precomputedAttributed, !lines.isEmpty {
            HStack(alignment: .top, spacing: 12) {
                if showsLineNumbers {
                    Text(MorphCodeGutterCache.shared.lineNumbersString(count: lines.count))
                        .font(.system(size: fontSize, design: .monospaced))
                        .foregroundStyle(AnymorphColor.fgQuaternary)
                        .multilineTextAlignment(.trailing)
                        .frame(width: gutterWidth, alignment: .trailing)
                        .fixedSize(horizontal: true, vertical: true)
                        .textSelection(.disabled)
                        .accessibilityHidden(true)
                }
                Text(precomputedAttributed)
                    .fixedSize(horizontal: true, vertical: true)
                    .frame(alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 1)
            .frame(minWidth: minRowWidth, alignment: .leading)
        } else if lazy || lines.count > 80 {
            LazyVStack(alignment: .leading, spacing: 0) { rows }
        } else {
            VStack(alignment: .leading, spacing: 0) { rows }
        }
    }

    private var gutterWidth: CGFloat {
        CGFloat(String(lines.count).count) * fontSize * 0.62 + 2
    }

    private var rows: some View {
        ForEach(lines.indices, id: \.self) { index in
            let lineNumber = index + 1
            let tokens = lines[index]
            let lineFindRanges = findLineRanges?(lineNumber) ?? []
            let lineAttr: AttributedString = {
                let base = tokens.isEmpty
                    ? AttributedString(" ")
                    : MorphSyntaxPalette.attributedLine(tokens, fontSize: fontSize)
                return lineFindRanges.isEmpty ? base : MorphFindTextHighlight.apply(to: base, ranges: lineFindRanges)
            }()
            let row = HStack(alignment: .firstTextBaseline, spacing: 12) {
                if showsLineNumbers {
                    Text(String(lineNumber))
                        .font(.system(size: fontSize - 1, design: .monospaced))
                        .foregroundStyle(AnymorphColor.fgQuaternary)
                        .frame(width: gutterWidth, alignment: .trailing)
                        .accessibilityHidden(true)
                }
                Text(lineAttr)
                    .fixedSize(horizontal: !wraps, vertical: true)
                    .frame(maxWidth: wraps ? .infinity : nil, alignment: .leading)
                    .background {
                        if lineFindRanges.contains(where: \.isActive), findFocusToken > 0 {
                            MorphFindScrollProbe(focusToken: findFocusToken, alwaysCenter: findAlwaysCenter)
                        }
                    }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 1)
            .frame(minWidth: minRowWidth, alignment: .leading)
            .background(rowBackground(index: index, tokens: tokens))
            #if os(iOS)
            if let anchorBuilder = findAnchorBuilder {
                row.id(anchorBuilder(lineNumber))
            } else if lazy || highlightedLine != nil {
                row.id(lineNumber)
            } else {
                row
            }
            #else
            if lazy || highlightedLine != nil {
                row.id(lineNumber)
            } else {
                row
            }
            #endif
        }
    }

    @ViewBuilder
    private func rowBackground(index: Int, tokens: [SyntaxToken]) -> some View {
        if index + 1 == highlightedLine {
            AnymorphColor.bgSelected
                .overlay(alignment: .leading) {
                    Rectangle().fill(AnymorphColor.fgTertiary).frame(width: 2)
                }
        } else if tintsDiffLines {
            switch tokens.first?.kind {
            case .diffAdd: MorphSyntaxPalette.diffAddBg
            case .diffRemove: MorphSyntaxPalette.diffRemoveBg
            case .diffHeader: MorphSyntaxPalette.diffHeaderBg
            default: Color.clear
            }
        } else {
            Color.clear
        }
    }
}

/// Bounded thread-safe cache for syntax-highlighted code blocks so SwiftUI body passes never re-tokenize unchanged
/// code and background thread prewarming can populate both tokens and styled `AttributedString`s off `@MainActor`.
final class SyntaxHighlightCache: @unchecked Sendable {
    static let shared = SyntaxHighlightCache()

    private struct Key: Hashable, Sendable {
        let language: String
        let codeKey: ByteExactKey

        init(language: String, code: String) {
            self.language = language
            self.codeKey = ByteExactKey(code)
        }
    }

    private struct Entry {
        let lines: [[SyntaxToken]]
        let metrics: MorphMarkdownLayout.CodeBlockMetrics
        var attributedBySize: [Int: AttributedString] = [:]
    }

    private let lock = NSLock()
    private var cache = MorphBoundedCache<Key, Entry>(maxEntries: 512)

    func clear() {
        lock.lock()
        let evicted = cache.removeAll()
        lock.unlock()
        _ = evicted
    }

    func trim(aggressive: Bool = false) {
        if aggressive {
            clear()
            return
        }
        lock.lock()
        let evicted = cache.trim()
        lock.unlock()
        _ = evicted
    }

    private static func buildAttributed(_ lines: [[SyntaxToken]], fontSize: CGFloat) -> AttributedString {
        MorphSyntaxPalette.attributedLines(lines, fontSize: fontSize, blankLineSpace: true)
    }

    func tokenize(_ code: String, language: String) -> [[SyntaxToken]] {
        tokenizeWithMetrics(code, language: language).lines
    }

    func tokenizeWithMetrics(_ code: String, language: String) -> (lines: [[SyntaxToken]], metrics: MorphMarkdownLayout.CodeBlockMetrics) {
        let key = Key(language: language, code: code)
        lock.lock()
        let lookup = cache.valueWithEvicted(forKey: key)
        lock.unlock()
        _ = lookup.evicted
        if let hit = lookup.value {
            return (hit.lines, hit.metrics)
        }

        let lines = MorphSyntaxHighlighter.tokenize(code, language: language)
        let metrics = MorphMarkdownLayout.codeBlockMetrics(code: code)
        lock.lock()
        let existing = cache.valueWithEvicted(forKey: key)
        if let winner = existing.value {
            lock.unlock()
            _ = existing.evicted
            return (winner.lines, winner.metrics)
        }
        let evicted = cache.insert(Entry(lines: lines, metrics: metrics), forKey: key)
        lock.unlock()
        _ = (existing.evicted, evicted)
        return (lines, metrics)
    }

    func renderedBlock(_ code: String, language: String, fontSize: CGFloat = 12) -> (lines: [[SyntaxToken]], attributed: AttributedString, metrics: MorphMarkdownLayout.CodeBlockMetrics) {
        let key = Key(language: language, code: code)
        let sizeKey = Int((fontSize * 10).rounded())
        var cachedLines: [[SyntaxToken]]?
        var cachedMetrics: MorphMarkdownLayout.CodeBlockMetrics?
        lock.lock()
        let lookup = cache.valueWithEvicted(forKey: key)
        lock.unlock()
        _ = lookup.evicted
        if let hit = lookup.value {
            if let attr = hit.attributedBySize[sizeKey] {
                return (hit.lines, attr, hit.metrics)
            }
            cachedLines = hit.lines
            cachedMetrics = hit.metrics
        }

        let lines = cachedLines ?? MorphSyntaxHighlighter.tokenize(code, language: language)
        let metrics = cachedMetrics ?? MorphMarkdownLayout.codeBlockMetrics(code: code)
        let attr = Self.buildAttributed(lines, fontSize: fontSize)
        lock.lock()
        let mutated = cache.mutateValue(forKey: key) { existing in
            existing.attributedBySize[sizeKey] = attr
        }
        if mutated.found {
            let updated = cache.valueWithEvicted(forKey: key)
            lock.unlock()
            _ = (mutated.evicted, updated.evicted)
            if let hit = updated.value {
                return (hit.lines, attr, hit.metrics)
            }
            return (lines, attr, metrics)
        }
        let evicted = cache.insert(Entry(lines: lines, metrics: metrics, attributedBySize: [sizeKey: attr]), forKey: key)
        lock.unlock()
        _ = (mutated.evicted, evicted)
        return (lines, attr, metrics)
    }
}

#if os(macOS)
private struct MorphMacHorizontalContentRoot<Content: View>: View {
    let content: Content
    let openURL: OpenURLAction

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.openURL, openURL)
    }
}

private final class MorphMacIntrinsicHostingView<Root: View>: NSHostingView<Root> {
    var onIntrinsicSizeInvalidated: (@MainActor () -> Void)?

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        onIntrinsicSizeInvalidated?()
    }
}

/// AppKit horizontal scroll container for overflowing code blocks and tables inside a vertical conversation.
/// Avoids SwiftUI `HostingScrollView` KVO cascades on parent scroll and forwards vertical-dominant trackpad
/// events straight to `nextResponder` with horizontal elasticity disabled so vertical scrolling never snags.
struct MorphMacHorizontalScrollView<Content: View>: NSViewRepresentable {
    var showsIndicators: Bool = false
    @ViewBuilder let content: Content

    func makeNSView(context: Context) -> MorphMacHorizontalNSScrollView<Content> {
        MorphMacHorizontalNSScrollView(
            rootView: content,
            showsIndicators: showsIndicators,
            openURL: context.environment.openURL
        )
    }

    func updateNSView(_ scrollView: MorphMacHorizontalNSScrollView<Content>, context: Context) {
        scrollView.update(
            rootView: content,
            showsIndicators: showsIndicators,
            openURL: context.environment.openURL
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView scrollView: MorphMacHorizontalNSScrollView<Content>, context: Context) -> CGSize? {
        scrollView.requiredFrameSize(proposedWidth: proposal.width)
    }
}

final class MorphMacHorizontalNSScrollView<Content: View>: NSScrollView {
    private let hostView: MorphMacIntrinsicHostingView<MorphMacHorizontalContentRoot<Content>>
    private var cachedIdealSize: CGSize?
    private var lastMeasuredIdealSize: CGSize = .zero
    private var lastScrollerStyle: NSScroller.Style = .overlay
    private var isUpdating = false
    private var isMeasuring = false

    init(rootView: Content, showsIndicators: Bool, openURL: OpenURLAction) {
        self.hostView = MorphMacIntrinsicHostingView(
            rootView: MorphMacHorizontalContentRoot(content: rootView, openURL: openURL)
        )
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = false
        hasHorizontalScroller = showsIndicators
        autohidesScrollers = true
        scrollerStyle = .overlay
        horizontalScrollElasticity = .none
        verticalScrollElasticity = .none
        usesPredominantAxisScrolling = true
        contentView.drawsBackground = false

        // `.intrinsicContentSize` is required for `hostView.fittingSize` to report SwiftUI's ideal size;
        // leaving `.minSize`/`.maxSize` off with `translatesAutoresizingMaskIntoConstraints = true` keeps
        // frame-based scrolling without upward Auto Layout constraint churn.
        hostView.sizingOptions = [.intrinsicContentSize]
        hostView.translatesAutoresizingMaskIntoConstraints = true
        hostView.autoresizingMask = []
        hostView.onIntrinsicSizeInvalidated = { [weak self] in
            self?.handleHostIntrinsicSizeInvalidation()
        }
        documentView = hostView
        lastScrollerStyle = scrollerStyle
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(rootView: Content, showsIndicators: Bool, openURL: OpenURLAction) {
        isUpdating = true
        cachedIdealSize = nil
        hostView.rootView = MorphMacHorizontalContentRoot(content: rootView, openURL: openURL)
        if hasHorizontalScroller != showsIndicators {
            hasHorizontalScroller = showsIndicators
        }
        isUpdating = false
        syncDocumentFrame()
    }

    func idealContentSize() -> CGSize {
        if let cachedIdealSize {
            return cachedIdealSize
        }
        isMeasuring = true
        let fitting = hostView.fittingSize
        isMeasuring = false
        let size = CGSize(
            width: fitting.width.isFinite ? max(0, ceil(fitting.width)) : 0,
            height: fitting.height.isFinite ? max(0, ceil(fitting.height)) : 0
        )
        cachedIdealSize = size
        lastMeasuredIdealSize = size
        return size
    }

    func requiredFrameSize(proposedWidth: CGFloat?) -> CGSize {
        let ideal = idealContentSize()
        let legacyScrollerHeight: Double
        if hasHorizontalScroller, scrollerStyle == .legacy {
            let controlSize = horizontalScroller?.controlSize ?? .regular
            let chrome = NSScrollView.frameSize(
                forContentSize: NSSize(width: 100, height: 100),
                horizontalScrollerClass: NSScroller.self,
                verticalScrollerClass: nil,
                borderType: borderType,
                controlSize: controlSize,
                scrollerStyle: .legacy
            )
            legacyScrollerHeight = max(0, ceil(Double(chrome.height - 100)))
        } else {
            legacyScrollerHeight = 0
        }
        let resolved = MorphMarkdownLayout.horizontalScrollContainerSize(
            proposedWidth: proposedWidth.map(Double.init),
            idealWidth: Double(ideal.width),
            idealHeight: Double(ideal.height),
            legacyHorizontalScrollerHeight: legacyScrollerHeight,
            autohidesScrollers: autohidesScrollers
        )
        return CGSize(width: resolved.width, height: resolved.height)
    }

    override func layout() {
        super.layout()
        if hasHorizontalScroller, scrollerStyle != lastScrollerStyle {
            lastScrollerStyle = scrollerStyle
            invalidateIntrinsicContentSize()
        }
        syncDocumentFrame()
    }

    private func handleHostIntrinsicSizeInvalidation() {
        cachedIdealSize = nil
        guard !isUpdating, !isMeasuring else { return }
        let previous = lastMeasuredIdealSize
        let next = idealContentSize()
        guard abs(next.width - previous.width) > 0.5 || abs(next.height - previous.height) > 0.5 else {
            return
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func syncDocumentFrame() {
        let clipSize = contentView.bounds.size
        let ideal = idealContentSize()
        let targetSize = NSSize(
            width: max(clipSize.width, ideal.width),
            height: max(clipSize.height, ideal.height)
        )
        if abs(hostView.frame.width - targetSize.width) > 0.5 || abs(hostView.frame.height - targetSize.height) > 0.5 {
            hostView.frame = NSRect(origin: .zero, size: targetSize)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let canScrollHorizontally = hostView.frame.width > contentView.bounds.width + 0.5
        if !canScrollHorizontally || abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) {
            nextResponder?.scrollWheel(with: event)
            return
        }
        super.scrollWheel(with: event)
    }
}
#endif

struct MorphMarkdownCodeBody: View, Equatable {
    @MainActor
    private final class StreamLexerBox {
        var state: MorphSyntaxHighlighter.IncrementalState?
        var lastKey: ByteExactKey?
        var lastLanguage: String?
        var lastLines: [[SyntaxToken]] = []
        var lastMetrics: MorphMarkdownLayout.CodeBlockMetrics?
        var lastAttributed: AttributedString?

        func tokenize(
            code: String,
            language: String,
            needsAttributed: Bool
        ) -> (lines: [[SyntaxToken]], attributed: AttributedString?, metrics: MorphMarkdownLayout.CodeBlockMetrics) {
            let key = ByteExactKey(code)
            if lastLanguage == language, lastKey == key, let metrics = lastMetrics {
                if needsAttributed {
                    if let attr = lastAttributed {
                        return (lastLines, attr, metrics)
                    }
                    let built = MorphSyntaxPalette.attributedLines(lastLines, fontSize: 12, blankLineSpace: true)
                    lastAttributed = built
                    return (lastLines, built, metrics)
                }
                return (lastLines, lastAttributed, metrics)
            }
            let (lines, nextState) = MorphSyntaxHighlighter.tokenizeIncremental(
                code,
                language: language,
                previous: lastLanguage == language ? state : nil
            )
            let metrics = MorphMarkdownLayout.codeBlockMetrics(code: code)
            let attr: AttributedString? = needsAttributed
                ? MorphSyntaxPalette.attributedLines(lines, fontSize: 12, blankLineSpace: true)
                : nil
            state = nextState
            lastKey = key
            lastLanguage = language
            lastLines = lines
            lastMetrics = metrics
            lastAttributed = attr
            return (lines, attr, metrics)
        }
    }

    let language: String?
    let text: String
    let wraps: Bool
    var cacheHighlight: Bool = true
    var findMessageId: String? = nil
    var quoteScope: [Int] = []
    var blockId: Int = 0
    var findState: CodeMessageFindState? = nil
    @State private var measuredWidth: CGFloat
    @State private var streamLexerBox = StreamLexerBox()

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.language == rhs.language
            && lhs.text.isByteEqual(to: rhs.text)
            && lhs.wraps == rhs.wraps
            && lhs.cacheHighlight == rhs.cacheHighlight
            && lhs.findMessageId == rhs.findMessageId
            && lhs.quoteScope == rhs.quoteScope
            && lhs.blockId == rhs.blockId
            && lhs.findState == rhs.findState
    }

    init(
        language: String?,
        text: String,
        wraps: Bool,
        cacheHighlight: Bool = true,
        findMessageId: String? = nil,
        quoteScope: [Int] = [],
        blockId: Int = 0,
        findState: CodeMessageFindState? = nil
    ) {
        self.language = language
        self.text = text
        self.wraps = wraps
        self.cacheHighlight = cacheHighlight
        self.findMessageId = findMessageId
        self.quoteScope = quoteScope
        self.blockId = blockId
        self.findState = findState
        #if os(macOS)
        self._measuredWidth = State(initialValue: 704)
        #else
        self._measuredWidth = State(initialValue: 360)
        #endif
    }

    var body: some View {
        let detectedLanguage = MorphSyntaxHighlighter.detectLanguage(hint: language, filePath: nil)
        let hasMatches = findState?.hasCodeMatches(blockId: blockId, quoteScope: quoteScope) == true
        #if os(iOS)
        // iOS renders via TextKit 1 (`MorphSelectableCodeTextView`); never waste CPU/RAM building an unused SwiftUI AttributedString.
        let (lines, metrics): ([[SyntaxToken]], MorphMarkdownLayout.CodeBlockMetrics) = {
            if cacheHighlight {
                return SyntaxHighlightCache.shared.tokenizeWithMetrics(text, language: detectedLanguage)
            }
            let streamed = streamLexerBox.tokenize(code: text, language: detectedLanguage, needsAttributed: false)
            return (streamed.lines, streamed.metrics)
        }()
        let numbered = lines.count >= 3
        let shouldScrollHorizontally = !wraps && MorphMarkdownLayout.codeBlockNeedsHorizontalScroll(
            metrics: metrics,
            fontSize: 12,
            availableWidth: Double(measuredWidth)
        )
        let codeRanges = findState?.codeBlockRanges(blockId: blockId, quoteScope: quoteScope) ?? []
        let codeFocusToken = codeRanges.contains(where: \.isActive) ? (findState?.focusToken ?? 0) : 0
        let codeAlwaysCenter = findState?.alwaysCenter ?? true
        Group {
            if wraps {
                MorphSelectableCodeTextView(
                    rawText: text,
                    language: detectedLanguage,
                    lines: lines,
                    showsLineNumbers: numbered,
                    wraps: true,
                    cacheHighlight: cacheHighlight,
                    findRanges: codeRanges,
                    findFocusToken: codeFocusToken,
                    findAlwaysCenter: codeAlwaysCenter
                )
            } else if shouldScrollHorizontally {
                ScrollView(.horizontal, showsIndicators: false) {
                    MorphSelectableCodeTextView(
                        rawText: text,
                        language: detectedLanguage,
                        lines: lines,
                        showsLineNumbers: numbered,
                        wraps: false,
                        cacheHighlight: cacheHighlight,
                        findRanges: codeRanges,
                        findFocusToken: codeFocusToken,
                        findAlwaysCenter: codeAlwaysCenter
                    )
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            } else {
                MorphSelectableCodeTextView(
                    rawText: text,
                    language: detectedLanguage,
                    lines: lines,
                    showsLineNumbers: numbered,
                    wraps: false,
                    cacheHighlight: cacheHighlight,
                    findRanges: codeRanges,
                    findFocusToken: codeFocusToken,
                    findAlwaysCenter: codeAlwaysCenter
                )
            }
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AnymorphColor.bgSubtle)
        .onGeometryChange(for: CGFloat.self) { proxy in
            (proxy.size.width / 8).rounded() * 8
        } action: { quantizedWidth in
            if quantizedWidth > 0, abs(quantizedWidth - measuredWidth) >= 8 {
                measuredWidth = quantizedWidth
            }
        }
        #else
        let needsPrecomputed = !wraps && !hasMatches
        let (lines, precomputedAttributed, metrics): ([[SyntaxToken]], AttributedString?, MorphMarkdownLayout.CodeBlockMetrics) = {
            if cacheHighlight {
                if needsPrecomputed {
                    let hit = SyntaxHighlightCache.shared.renderedBlock(text, language: detectedLanguage)
                    return (hit.lines, hit.attributed, hit.metrics)
                }
                let hit = SyntaxHighlightCache.shared.tokenizeWithMetrics(text, language: detectedLanguage)
                return (hit.lines, nil, hit.metrics)
            }
            let streamed = streamLexerBox.tokenize(
                code: text,
                language: detectedLanguage,
                needsAttributed: needsPrecomputed
            )
            return (streamed.lines, streamed.attributed, streamed.metrics)
        }()
        let numbered = lines.count >= 3
        let shouldScrollHorizontally = !wraps && MorphMarkdownLayout.codeBlockNeedsHorizontalScroll(
            metrics: metrics,
            fontSize: 12,
            availableWidth: Double(measuredWidth)
        )
        let lineRangesLookup: ((Int) -> [CodeFindRange])? = hasMatches
            ? { line in findState?.codeLineRanges(blockId: blockId, line: line, quoteScope: quoteScope) ?? [] }
            : nil
        Group {
            if wraps {
                MorphCodeLines(
                    lines: lines,
                    showsLineNumbers: numbered,
                    wraps: true,
                    findLineRanges: lineRangesLookup,
                    findFocusToken: hasMatches ? (findState?.focusToken ?? 0) : 0,
                    findAlwaysCenter: findState?.alwaysCenter ?? true
                )
            } else if shouldScrollHorizontally {
                MorphMacHorizontalScrollView(showsIndicators: false) {
                    MorphCodeLines(
                        lines: lines,
                        showsLineNumbers: numbered,
                        precomputedAttributed: precomputedAttributed,
                        findLineRanges: lineRangesLookup,
                        findFocusToken: hasMatches ? (findState?.focusToken ?? 0) : 0,
                        findAlwaysCenter: findState?.alwaysCenter ?? true
                    )
                    .textSelection(.enabled)
                }
            } else {
                MorphCodeLines(
                    lines: lines,
                    showsLineNumbers: numbered,
                    precomputedAttributed: precomputedAttributed,
                    findLineRanges: lineRangesLookup,
                    findFocusToken: hasMatches ? (findState?.focusToken ?? 0) : 0,
                    findAlwaysCenter: findState?.alwaysCenter ?? true
                )
            }
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .background(AnymorphColor.bgSubtle)
        .onGeometryChange(for: CGFloat.self) { proxy in
            (proxy.size.width / 8).rounded() * 8
        } action: { quantizedWidth in
            if quantizedWidth > 0, abs(quantizedWidth - measuredWidth) >= 8 {
                measuredWidth = quantizedWidth
            }
        }
        #endif
    }
}

/// Codex-style fenced code block: language label, syntax colors, line numbers from three lines on, a wrap toggle
/// and one-click clipboard copy.
private struct MorphMarkdownCodeBlock: View {
    let language: String?
    let text: String
    var cacheHighlight: Bool = true
    var findMessageId: String? = nil
    var quoteScope: [Int] = []
    var blockId: Int = 0
    var findState: CodeMessageFindState? = nil
    @State private var copied = false
    @State private var wraps = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text(language?.isEmpty == false ? language! : "code")
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary, monospaced: true)
                Spacer()
                Button {
                    wraps.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "text.word.spacing")
                            .font(.system(size: 10, weight: .medium))
                        Text(L("Wrap"))
                            .anymorphText(.caption, weight: wraps ? .emphasis : .base, holdingWidthAt: .emphasis, color: wraps ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                    }
                    .foregroundStyle(wraps ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .accessibilityAddTraits(wraps ? .isSelected : [])
                .help(wraps ? L("Disable Line Wrap") : L("Wrap Long Lines"))
                Button {
                    MorphClipboard.copy(text)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.4))
                        copied = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        MorphLucideIcon(copied ? .check : .copy, size: 12)
                        Text(copied ? L("Copied") : L("Copy"))
                            .anymorphText(.caption, weight: .base, color: copied ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                    }
                    .foregroundStyle(copied ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(AnymorphColor.bgSurface)

            AnymorphDivider()

            MorphMarkdownCodeBody(
                language: language,
                text: text,
                wraps: wraps,
                cacheHighlight: cacheHighlight,
                findMessageId: findMessageId,
                quoteScope: quoteScope,
                blockId: blockId,
                findState: findState
            )
            .equatable()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                .strokeBorder(AnymorphColor.strokeLight, lineWidth: 1)
        )
    }
}

/// Lays its children out left to right at their own sizes and starts a new line when the next one would not fit.
/// SwiftUI has no wrapping stack, so image groups use this. With `fillsLines` every line spans the full width, as
/// a card's buttons do.
struct MorphFlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8
    /// `.trailing` pushes every line to the right edge, as under the member's own message.
    var alignment: HorizontalAlignment = .leading
    /// Widens each line's children, the narrowest first, until the line spans the full width, so they come out the
    /// same width wherever that fits. The children must take the extra width, as a button whose label has
    /// `.frame(maxWidth: .infinity)` does.
    var fillsLines = false

    private struct Arrangement {
        var sizes: [CGSize] = []
        var lines: [Range<Int>] = []
        var lineWidths: [CGFloat] = []
        var lineHeights: [CGFloat] = []
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> Arrangement {
        var arrangement = Arrangement()
        // A child that takes the width it is offered would measure the whole line, so filled lines start from each
        // child's own size.
        let measuring = fillsLines ? ProposedViewSize.unspecified : ProposedViewSize(width: width, height: nil)
        arrangement.sizes = subviews.map { $0.sizeThatFits(measuring) }
        var lineStart = 0
        var lineWidth: CGFloat = 0
        var lineHeight: CGFloat = 0
        for (index, size) in arrangement.sizes.enumerated() {
            let wanted = index == lineStart ? size.width : lineWidth + spacing + size.width
            if index > lineStart, wanted > width {
                arrangement.lines.append(lineStart..<index)
                arrangement.lineWidths.append(lineWidth)
                arrangement.lineHeights.append(lineHeight)
                lineStart = index
                lineWidth = size.width
                lineHeight = size.height
            } else {
                lineWidth = wanted
                lineHeight = max(lineHeight, size.height)
            }
        }
        if lineStart < arrangement.sizes.count {
            arrangement.lines.append(lineStart..<arrangement.sizes.count)
            arrangement.lineWidths.append(lineWidth)
            arrangement.lineHeights.append(lineHeight)
        }
        return arrangement
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let arrangement = arrange(subviews, width: proposal.width ?? .infinity)
        let gaps = lineSpacing * CGFloat(max(arrangement.lines.count - 1, 0))
        let widestLine = arrangement.lineWidths.max() ?? 0
        // Filled lines reach the offered width when there is a finite one.
        let offeredWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 0
        return CGSize(
            width: fillsLines ? max(widestLine, offeredWidth) : widestLine,
            height: arrangement.lineHeights.reduce(0, +) + gaps
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arrangement = arrange(subviews, width: bounds.width)
        var y = bounds.minY
        for (lineIndex, line) in arrangement.lines.enumerated() {
            let gaps = spacing * CGFloat(line.count - 1)
            let ownWidths = line.map { arrangement.sizes[$0].width }
            let widths = fillsLines ? Self.filled(ownWidths, toWidth: bounds.width - gaps) : ownWidths
            let lineWidth = widths.reduce(0, +) + gaps
            var x = alignment == .trailing ? bounds.maxX - lineWidth : bounds.minX
            for (index, width) in zip(line, widths) {
                subviews[index].place(
                    at: CGPoint(x: x, y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: width, height: arrangement.sizes[index].height)
                )
                x += width + spacing
            }
            y += arrangement.lineHeights[lineIndex] + lineSpacing
        }
    }

    /// Widths for one line's children that add up to `total`: the narrow ones grow to a shared width, and a child
    /// already wider than that share keeps its own.
    private static func filled(_ widths: [CGFloat], toWidth total: CGFloat) -> [CGFloat] {
        var remaining = total
        var growing = widths.count
        var shared: CGFloat = 0
        for width in widths.sorted(by: >) {
            shared = remaining / CGFloat(growing)
            guard width > shared else { break }
            remaining -= width
            growing -= 1
        }
        return widths.map { max($0, shared) }
    }
}

// A Mac warm pane remains mounted even when AppKit parks its hosting view offscreen.
@MainActor @Observable
final class MorphCodeMediaVisibility {
    var isVisible: Bool

    init(isVisible: Bool) {
        self.isVisible = isVisible
    }
}

extension EnvironmentValues {
    @Entry var morphMacCodeMediaVisibility: MorphCodeMediaVisibility? = nil
    @Entry var morphCodeMediaActive = true
    @Entry var morphCodeMediaRevision = 0
}

/// Inline image card for Markdown replies, tool-generated charts/screenshots, and attachments.
/// Supports local disk paths, `data:image/...;base64,...`, public URLs, and authenticated workspace loaders.
/// The card is exactly as big as the picture: it keeps the picture's proportions, never grows past its own size, the
/// space it is given or `maxHeight`, and leaves no empty margin beside it.
public struct MorphInlineImageView: View {
    public static let singleMaxHeight: CGFloat = 360
    public static let groupedMaxHeight: CGFloat = 280

    public let source: String
    public var alt: String
    public var maxHeight: CGFloat
    public var maxWidth: CGFloat
    public var knownSize: CGSize?
    public var preloadedData: Data?
    public var loader: ((String) async -> Data?)?
    public var onTap: ((String, Data) -> Void)?

    @Environment(\.morphCodeMediaActive) private var codeMediaActive
    @Environment(\.morphMacCodeMediaVisibility) private var macMediaVisibility
    @Environment(\.morphCodeMediaRevision) private var codeMediaRevision
    @State private var loadedSource: String?
    @State private var loadedData: Data?
    @State private var decodedImage: (image: Image, size: CGSize)?
    @State private var parsedSVG: (markup: String, viewBox: CGSize?)?
    @State private var failed = false
    @State private var retryCount = 0

    public init(
        source: String,
        alt: String = "",
        maxHeight: CGFloat = 360,
        maxWidth: CGFloat = .infinity,
        knownSize: CGSize? = nil,
        preloadedData: Data? = nil,
        loader: ((String) async -> Data?)? = nil,
        onTap: ((String, Data) -> Void)? = nil
    ) {
        self.source = source
        self.alt = alt
        self.maxHeight = maxHeight
        self.maxWidth = maxWidth
        self.knownSize = knownSize
        self.preloadedData = preloadedData
        self.loader = loader
        self.onTap = onTap
    }

    private var imageShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
    }

    public var body: some View {
        let effectiveData = preloadedData ?? (loadedSource == source ? loadedData : nil)
        let activeSVG = (loadedSource == source || preloadedData != nil) ? parsedSVG : nil
        let frame1Cached: (image: Image, size: CGSize, data: Data?)? = {
            guard decodedImage == nil, activeSVG == nil, !refreshesOnAppearance else { return nil }
            return Self.cachedDecoded(forSource: source, maxHeight: maxHeight)
        }()
        let activeDecoded = (loadedSource == source || preloadedData != nil ? decodedImage : nil)
            ?? frame1Cached.map { ($0.image, $0.size) }
        let interactiveData = effectiveData ?? frame1Cached?.data

        VStack(alignment: .leading, spacing: 6) {
            if let svg = activeSVG, let data = effectiveData {
                let svgSize = Self.svgPreferredSize(viewBox: svg.viewBox, maxWidth: maxWidth, maxHeight: maxHeight)
                MorphInlineSVGView(svg: svg.markup)
                    .frame(maxWidth: svgSize.width)
                    .frame(height: svgSize.height)
                    .background(AnymorphColor.bgBase)
                    .clipShape(imageShape)
                    .overlay(imageShape.strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
                    .contextMenu { imageMenu(data) }
                if !alt.isEmpty {
                    Text(alt)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(2)
                        .frame(maxWidth: svgSize.width, alignment: .leading)
                }
            } else if let decoded = activeDecoded {
                // The widest the picture gets: its own width, `maxWidth`, or the width of `maxHeight` of it. A smaller
                // space given by the parent narrows it further, and its height follows.
                let width = min(Self.fittedWidth(of: decoded.size, maxHeight: maxHeight), maxWidth)
                decoded.image
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: width)
                    .clipShape(imageShape)
                    .overlay(imageShape.strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
                    .contentShape(imageShape)
                    .morphPointerCursor(onTap != nil)
                    .onTapGesture {
                        guard let onTap else { return }
                        let title = alt.isEmpty ? Self.displayName(source) : alt
                        if let data = interactiveData {
                            onTap(title, data)
                        } else {
                            let src = source
                            let currentLoader = loader
                            Task {
                                if let data = await Self.resolveData(source: src, loader: currentLoader) {
                                    onTap(title, data)
                                }
                            }
                        }
                    }
                    .contextMenu {
                        if let data = interactiveData {
                            imageMenu(data)
                        }
                    }
                if !alt.isEmpty {
                    // Under the picture and never wider than it.
                    Text(alt)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(2)
                        .frame(maxWidth: width, alignment: .leading)
                }
            } else if failed {
                HStack(spacing: 8) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                    Text(alt.isEmpty ? L("Unable to load image (%@)", source) : L("%@ · Failed to load", alt))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button(L("Retry")) {
                        retryCount += 1
                    }
                    .morphPill(.secondary, height: 22)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: 360, alignment: .leading)
                .background(imageShape.fill(AnymorphColor.bgGrouped))
            } else if let knownSize, knownSize.width > 0, knownSize.height > 0 {
                let fittedW = min(Self.fittedWidth(of: knownSize, maxHeight: maxHeight), maxWidth)
                let aspectRatio = knownSize.width / knownSize.height
                ZStack {
                    imageShape
                        .fill(AnymorphColor.bgGrouped)
                        .overlay(imageShape.strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
                    ProgressView().controlSize(.small)
                }
                .aspectRatio(aspectRatio, contentMode: .fit)
                .frame(maxWidth: fittedW, maxHeight: min(knownSize.height, maxHeight))
                if !alt.isEmpty {
                    Text(alt)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(2)
                        .frame(maxWidth: fittedW, alignment: .leading)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("Loading image…"))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .fixedSize()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 14)
                .background(imageShape.fill(AnymorphColor.bgGrouped))
            }
        }
        .task(id: loadID) {
            guard loadID.isActive else { return }
            if loadedSource != source {
                loadedSource = source
                loadedData = nil
                decodedImage = nil
                parsedSVG = nil
                failed = false
            }
            if let preloadedData {
                if Self.isSVG(data: preloadedData, source: source) {
                    if parsedSVG == nil {
                        let parsed = await Task.detached(priority: .userInitiated) {
                            Self.parseSVG(data: preloadedData)
                        }.value
                        guard !Task.isCancelled else { return }
                        parsedSVG = parsed
                        decodedImage = nil
                    }
                } else if decodedImage == nil {
                    let maxH = maxHeight
                    let src = source
                    let decoded = await Task.detached(priority: .userInitiated) {
                        Self.cachedOrDecode(preloadedData, source: src, maxHeight: maxH, cacheDecoded: true)
                    }.value
                    guard !Task.isCancelled else { return }
                    decodedImage = decoded
                }
                return
            }
            if !refreshesOnAppearance, let hit = Self.cachedDecoded(forSource: source, maxHeight: maxHeight) {
                decodedImage = (hit.image, hit.size)
                if let cachedBytes = hit.data {
                    loadedData = cachedBytes
                    return
                }
            }
            if (loadedData != nil || decodedImage != nil) && !refreshesOnAppearance { return }
            failed = false
            let data = await Self.resolveData(source: source, loader: loader)
            guard !Task.isCancelled else { return }
            guard let data else {
                loadedData = nil
                decodedImage = nil
                parsedSVG = nil
                failed = true
                return
            }
            if Self.isSVG(data: data, source: source) {
                let parsed = await Task.detached(priority: .userInitiated) {
                    Self.parseSVG(data: data)
                }.value
                guard !Task.isCancelled else { return }
                loadedData = data
                parsedSVG = parsed
                decodedImage = nil
                if parsed == nil {
                    failed = true
                }
                return
            }
            let maxH = maxHeight
            let src = source
            let cacheDecoded = !isWebSource || MorphFileViewerSupport.isImmutableCodeMediaSource(source)
            let decoded = await Task.detached(priority: .userInitiated) {
                Self.cachedOrDecode(data, source: src, maxHeight: maxH, cacheDecoded: cacheDecoded)
            }.value
            guard !Task.isCancelled else { return }
            if let decoded {
                loadedData = data
                parsedSVG = nil
                decodedImage = decoded
            } else {
                loadedData = nil
                decodedImage = nil
                parsedSVG = nil
                failed = true
            }
        }
    }

    /// Right-click: Open Preview, Copy Image, Save Image…, and the address the picture came from.
    private func imageMenu(_ data: Data) -> some View {
        let title = alt.isEmpty ? Self.displayName(source) : alt
        return MorphImageMenuItems(
            source: source,
            data: data,
            name: Self.displayName(source),
            onOpen: onTap.map { tap in { tap(title, data) } }
        )
    }

    private struct LoadID: Equatable {
        let source: String
        let retry: Int
        let isActive: Bool
        let revision: Int
    }

    private var loadID: LoadID {
        let refreshes = refreshesOnAppearance
        let active = !refreshes || (codeMediaActive && (macMediaVisibility?.isVisible ?? true))
        return LoadID(source: source, retry: retryCount, isActive: active, revision: refreshes && active ? codeMediaRevision : 0)
    }

    private var isWebSource: Bool {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://")
    }

    private var refreshesOnAppearance: Bool {
        preloadedData == nil
            && !MorphFileViewerSupport.isImmutableCodeMediaSource(source)
            && (isWebSource || (loader != nil && MorphFileViewerSupport.requiresFreshData(source)))
    }

    nonisolated static func isSVG(data: Data, source: String) -> Bool {
        let lowerSource = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowerSource.hasPrefix("data:image/svg+xml") { return true }
        let withoutQuery = lowerSource.split(separator: "?").first.map(String.init) ?? lowerSource
        if withoutQuery.hasSuffix(".svg") { return true }
        let prefix = String(decoding: data.prefix(512), as: UTF8.self).lowercased()
        return prefix.contains("<svg")
    }

    private nonisolated static let svgViewBoxRegex = try? NSRegularExpression(
        pattern: #"viewBox\s*=\s*["']\s*[-\d.]+\s+[-\d.]+\s+([\d.]+)\s+([\d.]+)\s*["']"#,
        options: [.caseInsensitive]
    )

    private nonisolated static func parseSVG(data: Data) -> (markup: String, viewBox: CGSize?)? {
        guard let markup = String(data: data, encoding: .utf8) else { return nil }
        return (markup, svgViewBoxSize(markup))
    }

    private nonisolated static func svgViewBoxSize(_ svg: String) -> CGSize? {
        guard let regex = svgViewBoxRegex,
              let match = regex.firstMatch(in: svg, range: NSRange(svg.startIndex..., in: svg)),
              match.numberOfRanges >= 3,
              let wRange = Range(match.range(at: 1), in: svg),
              let hRange = Range(match.range(at: 2), in: svg),
              let w = Double(svg[wRange]), let h = Double(svg[hRange]), w > 0, h > 0 else {
            return nil
        }
        return CGSize(width: w, height: h)
    }

    private nonisolated static func svgPreferredSize(viewBox: CGSize?, maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
        let preferredWidth: CGFloat
        if let vb = viewBox {
            preferredWidth = min(max(120, min(600, fittedWidth(of: vb, maxHeight: maxHeight))), maxWidth)
        } else {
            preferredWidth = min(420, maxWidth)
        }
        let preferredHeight: CGFloat
        if let vb = viewBox {
            let effectiveWidth = preferredWidth.isFinite ? preferredWidth : 420
            let aspectH = effectiveWidth * (vb.height / vb.width)
            preferredHeight = min(max(80, min(maxHeight, aspectH)), maxHeight)
        } else {
            preferredHeight = min(240, maxHeight)
        }
        return CGSize(width: preferredWidth, height: preferredHeight)
    }

    /// The width a picture of `size` takes at the tallest allowed: never past its own size, never past `maxHeight`.
    nonisolated static func fittedWidth(of size: CGSize, maxHeight: CGFloat) -> CGFloat {
        guard size.width > 0, size.height > 0 else { return 0 }
        return min(size.height, maxHeight) * size.width / size.height
    }

    /// Bounded memory cache for downsampled inline images so SwiftUI body passes never re-decode raw bytes
    /// and huge 4K screenshots stay within a tight ImageIO memory budget.
    private final class DecodedImageEntry: NSObject, @unchecked Sendable {
        let image: Image
        let size: CGSize
        let data: Data?
        init(image: Image, size: CGSize, data: Data?) {
            self.image = image
            self.size = size
            self.data = data
        }
    }

    nonisolated(unsafe) private static let decodedCache: NSCache<NSString, DecodedImageEntry> = {
        let cache = NSCache<NSString, DecodedImageEntry>()
        cache.countLimit = 48
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    nonisolated static func trimDecodedCache() {
        decodedCache.removeAllObjects()
    }

    private nonisolated static func maxPixelSize(for maxHeight: CGFloat) -> Int {
        max(512, min(1600, Int(ceil(maxHeight * 2.5))))
    }

    private nonisolated static func sourceCacheKey(source: String, maxHeight: CGFloat) -> NSString? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("data:") else { return nil }
        return "\(trimmed)|\(maxPixelSize(for: maxHeight))" as NSString
    }

    /// Synchronous frame-1 cache lookup by immutable `source|maxPixelSize` without hashing or decoding raw bytes.
    nonisolated static func cachedDecoded(forSource source: String, maxHeight: CGFloat) -> (image: Image, size: CGSize, data: Data?)? {
        guard let key = sourceCacheKey(source: source, maxHeight: maxHeight),
              let hit = decodedCache.object(forKey: key) else {
            return nil
        }
        return (hit.image, hit.size, hit.data)
    }

    /// Decodes (and downsamples to display pixel size when large) with bounded caching.
    nonisolated static func cachedOrDecode(
        _ data: Data,
        source: String = "",
        maxHeight: CGFloat,
        cacheDecoded: Bool = true
    ) -> (image: Image, size: CGSize)? {
        let maxPixels = maxPixelSize(for: maxHeight)
        let key: NSString?
        if cacheDecoded {
            if let sourceKey = sourceCacheKey(source: source, maxHeight: maxHeight) {
                key = sourceKey
            } else {
                key = "\(SHA256.hash(data: data)):\(maxPixels)" as NSString
            }
        } else {
            key = nil
        }
        if let key, let hit = decodedCache.object(forKey: key) {
            return (hit.image, hit.size)
        }
        let decoded: (image: Image, size: CGSize)?
        let pixelCost: Int
        if let imgSource = CGImageSourceCreateWithData(data as CFData, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(imgSource, 0, options as CFDictionary),
               cg.width > 0, cg.height > 0 {
                let ptSize = CGSize(width: CGFloat(cg.width) / 2.0, height: CGFloat(cg.height) / 2.0)
                #if os(macOS)
                let img = Image(nsImage: NSImage(cgImage: cg, size: ptSize))
                #else
                let img = Image(uiImage: UIImage(cgImage: cg, scale: 2.0, orientation: .up))
                #endif
                decoded = (img, ptSize)
                pixelCost = cg.bytesPerRow * cg.height
            } else {
                decoded = decode(data)
                pixelCost = data.count * 4
            }
        } else {
            decoded = decode(data)
            pixelCost = data.count * 4
        }
        guard let decoded else { return nil }
        if let key {
            let retainedData: Data? = data.count <= 4 * 1024 * 1024 ? data : nil
            let totalCost = max(1, pixelCost + (retainedData?.count ?? 0))
            decodedCache.setObject(
                DecodedImageEntry(image: decoded.image, size: decoded.size, data: retainedData),
                forKey: key,
                cost: totalCost
            )
        }
        return decoded
    }

    /// The picture and its size in points, or nil when the data is not an image.
    nonisolated static func decode(_ data: Data) -> (image: Image, size: CGSize)? {
        #if os(macOS)
        guard let ns = NSImage(data: data), ns.size.width > 0, ns.size.height > 0 else { return nil }
        return (Image(nsImage: ns), ns.size)
        #else
        guard let ui = UIImage(data: data), ui.size.width > 0, ui.size.height > 0 else { return nil }
        return (Image(uiImage: ui), ui.size)
        #endif
    }

    /// A name for an image without alt text: the file name of its path or link, "이미지" for inline data.
    static func displayName(_ source: String) -> String {
        guard !source.hasPrefix("data:") else { return L("Image") }
        let withoutQuery = source.split(separator: "?").first.map(String.init) ?? source
        let name = (withoutQuery as NSString).lastPathComponent
        return name.isEmpty ? L("Image") : name
    }

    public static func swiftUIImage(from data: Data) -> Image? {
        decode(data)?.image
    }

    private nonisolated static func resolveInlineOrLocalData(trimmed: String) -> Data? {
        if trimmed.hasPrefix("data:image/"), let comma = trimmed.firstIndex(of: ",") {
            let header = String(trimmed[..<comma]).lowercased()
            let payload = String(trimmed[trimmed.index(after: comma)...])
            if header.contains(";base64") {
                if let data = Data(base64Encoded: payload, options: .ignoreUnknownCharacters) {
                    return data
                }
            } else if header.contains("image/svg+xml") {
                let decoded = payload.removingPercentEncoding ?? payload
                if let data = decoded.data(using: .utf8) {
                    return data
                }
            }
        }
        #if os(macOS)
        if trimmed.hasPrefix("file://"), let url = URL(string: trimmed), FileManager.default.fileExists(atPath: url.path) {
            if let data = try? Data(contentsOf: url) { return data }
        }
        if trimmed.hasPrefix("/"), !trimmed.hasPrefix("/v1/"), FileManager.default.fileExists(atPath: trimmed) {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: trimmed)) { return data }
        }
        #endif
        return nil
    }

    private nonisolated static func resolveRemoteData(trimmed: String) async -> Data? {
        guard let url = URL(string: trimmed), url.scheme == "http" || url.scheme == "https" else {
            return nil
        }
        let isImmutable = MorphFileViewerSupport.isImmutableCodeMediaSource(trimmed)
        if isImmutable, let cached = CodeImageDiskCache.shared.read(forKey: trimmed) {
            return cached
        }
        let request = MorphFileViewerSupport.freshRequest(URLRequest(url: url))
        if let (data, resp) = try? await URLSession.shared.data(for: request),
           let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
            if isImmutable {
                CodeImageDiskCache.shared.writeAsync(data, forKey: trimmed)
            }
            return data
        }
        return nil
    }

    static func resolveData(source: String, loader: ((String) async -> Data?)?) async -> Data? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if let local = await Task.detached(priority: .userInitiated, operation: {
            Self.resolveInlineOrLocalData(trimmed: trimmed)
        }).value {
            return local
        }
        if let loader, let data = await loader(trimmed) {
            return data
        }
        return await resolveRemoteData(trimmed: trimmed)
    }

    nonisolated static func resolveSendableData(
        source: String,
        loader: (@Sendable (String) async -> Data?)?
    ) async -> Data? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if let local = Self.resolveInlineOrLocalData(trimmed: trimmed) {
            return local
        }
        if let loader, let data = await loader(trimmed) {
            return data
        }
        return await resolveRemoteData(trimmed: trimmed)
    }
}

/// Lightweight sandboxed WKWebView renderer for inline SVG images (`image/svg+xml` or `.svg` files)
/// where `UIImage(data:)` / `NSImage(data:)` cannot decode vector markup reliably.
private struct MorphInlineSVGView: View {
    let svg: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        MorphInlineSVGWebView(svg: svg, isDark: colorScheme == .dark)
    }
}

#if os(macOS)
private struct MorphInlineSVGWebView: NSViewRepresentable {
    let svg: String
    let isDark: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = MorphInlineWKWebView(frame: .zero, configuration: config, forwardsScrollWheel: true)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        loadIfNeeded(webView, coordinator: context.coordinator)
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        loadIfNeeded(nsView, coordinator: context.coordinator)
    }

    private func loadIfNeeded(_ webView: WKWebView, coordinator: Coordinator) {
        let key = MorphRenderedHTMLDocumentKey(source: svg, isDark: isDark, variant: 1, reloadNonce: 0)
        guard coordinator.lastKey != key else { return }
        coordinator.lastKey = key
        webView.loadHTMLString(Self.wrapHTML(svg: svg, isDark: isDark), baseURL: nil)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastKey: MorphRenderedHTMLDocumentKey?

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            if navigationAction.navigationType == .other,
               navigationAction.request.url?.absoluteString == "about:blank" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }
    }

    static func wrapHTML(svg: String, isDark: Bool) -> String {
        let fg = isDark ? "#FAFAFA" : "#161616"
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        <style>
          html, body {
            margin: 0; padding: 8px;
            width: 100%; height: 100%;
            box-sizing: border-box;
            background: transparent;
            color: \(fg);
            display: flex; align-items: center; justify-content: center;
            overflow: hidden;
          }
          svg {
            max-width: 100%;
            max-height: 100%;
            width: auto;
            height: auto;
            display: block;
          }
        </style>
        </head>
        <body>\(svg)</body>
        </html>
        """
    }
}
#else
private struct MorphInlineSVGWebView: UIViewRepresentable {
    let svg: String
    let isDark: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.backgroundColor = .clear
        loadIfNeeded(webView, coordinator: context.coordinator)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        loadIfNeeded(uiView, coordinator: context.coordinator)
    }

    private func loadIfNeeded(_ webView: WKWebView, coordinator: Coordinator) {
        let key = MorphRenderedHTMLDocumentKey(source: svg, isDark: isDark, variant: 1, reloadNonce: 0)
        guard coordinator.lastKey != key else { return }
        coordinator.lastKey = key
        webView.loadHTMLString(Self.wrapHTML(svg: svg, isDark: isDark), baseURL: nil)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastKey: MorphRenderedHTMLDocumentKey?

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            if navigationAction.navigationType == .other,
               navigationAction.request.url?.absoluteString == "about:blank" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }
    }

    static func wrapHTML(svg: String, isDark: Bool) -> String {
        let fg = isDark ? "#FAFAFA" : "#161616"
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        <style>
          html, body {
            margin: 0; padding: 8px;
            width: 100%; height: 100%;
            box-sizing: border-box;
            background: transparent;
            color: \(fg);
            display: flex; align-items: center; justify-content: center;
            overflow: hidden;
          }
          svg {
            max-width: 100%;
            max-height: 100%;
            width: auto;
            height: auto;
            display: block;
          }
        </style>
        </head>
        <body>\(svg)</body>
        </html>
        """
    }
}
#endif

public struct MorphLightboxImageSlide: Identifiable, Equatable {
    public let id: String
    public let title: String
    public let data: Data?
    public let loadData: (@Sendable () async -> Data?)?
    public let loadOriginal: (@Sendable () async -> Data?)?

    public init(
        id: String = UUID().uuidString,
        title: String,
        data: Data? = nil,
        loadData: (@Sendable () async -> Data?)? = nil,
        loadOriginal: (@Sendable () async -> Data?)? = nil
    ) {
        self.id = id
        self.title = title
        self.data = data
        self.loadData = loadData
        self.loadOriginal = loadOriginal
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.data == rhs.data
    }
}

public struct MorphLightboxImageItem: Identifiable, Equatable {
    public let id = UUID()
    public let slides: [MorphLightboxImageSlide]
    public let initialIndex: Int

    public var initialSlide: MorphLightboxImageSlide {
        let state = MorphLightboxGalleryState(count: slides.count, currentIndex: initialIndex)
        return slides[state.currentIndex]
    }

    public var title: String { initialSlide.title }
    public var data: Data { initialSlide.data ?? Data() }
    public var loadOriginal: (@Sendable () async -> Data?)? { initialSlide.loadOriginal }

    public init(
        title: String,
        data: Data,
        loadOriginal: (@Sendable () async -> Data?)? = nil
    ) {
        self.slides = [
            MorphLightboxImageSlide(
                title: title,
                data: data,
                loadOriginal: loadOriginal
            )
        ]
        self.initialIndex = 0
    }

    public init(
        slides: [MorphLightboxImageSlide],
        initialIndex: Int = 0
    ) {
        precondition(!slides.isEmpty, "MorphLightboxImageItem requires at least one slide")
        self.slides = slides
        self.initialIndex = MorphLightboxGalleryState(count: slides.count, currentIndex: initialIndex).currentIndex
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.initialIndex == rhs.initialIndex && lhs.slides == rhs.slides
    }
}

/// Syntax-tinted unified diff card shared by inline turn blocks and the Git inspector.
public struct MorphDiffBlockView: View, Equatable {
    public let title: String
    public let diffText: String
    public var defaultCollapsed: Bool
    private let addedCount: Int
    private let removedCount: Int
    private let previewLines: [String]
    @State private var collapsed: Bool
    @State private var copied = false

    public nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.title == rhs.title
            && lhs.diffText.isByteEqual(to: rhs.diffText)
            && lhs.defaultCollapsed == rhs.defaultCollapsed
    }

    public init(title: String = L("Changes (Diff)"), diffText: String, defaultCollapsed: Bool = false) {
        self.title = title
        self.diffText = diffText
        self.defaultCollapsed = defaultCollapsed
        let allLines = diffText.components(separatedBy: .newlines)
        var add = 0
        var del = 0
        for line in allLines {
            if line.hasPrefix("+"), !line.hasPrefix("+++") { add += 1 }
            else if line.hasPrefix("-"), !line.hasPrefix("---") { del += 1 }
        }
        self.addedCount = add
        self.removedCount = del
        self.previewLines = Array(allLines.prefix(260))
        _collapsed = State(initialValue: defaultCollapsed)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(AnymorphMotion.fast) { collapsed.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AnymorphColor.fgTertiary)
                        Text(title)
                            .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                            .lineLimit(1)
                        if addedCount > 0 {
                            Text("+\(addedCount)")
                                .anymorphText(.caption, weight: .emphasis, color: MorphSyntaxPalette.diffAddFg, monospaced: true)
                        }
                        if removedCount > 0 {
                            Text("-\(removedCount)")
                                .anymorphText(.caption, weight: .emphasis, color: MorphSyntaxPalette.diffRemoveFg, monospaced: true)
                        }
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(AnymorphColor.fgQuaternary)
                            .rotationEffect(.degrees(collapsed ? 0 : 90))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)

                Spacer()

                Button {
                    MorphClipboard.copy(diffText)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.4))
                        copied = false
                    }
                } label: {
                    MorphLucideIcon(copied ? .check : .copy, size: 12)
                        .foregroundStyle(AnymorphColor.fgTertiary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.morphPlain)
                .help(L("Copy Patch"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(AnymorphColor.bgSurface)

            if !collapsed {
                AnymorphDivider()
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(previewLines.enumerated()), id: \.offset) { _, line in
                            Text(line.isEmpty ? " " : line)
                                .anymorphText(.caption, weight: line.hasPrefix("@@") ? .emphasis : .base, color: diffForeground(line), monospaced: true)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(diffBackground(line))
                        }
                    }
                    .padding(.vertical, 6)
                }
                .textSelection(.enabled)
                .background(AnymorphColor.bgCard)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                .strokeBorder(AnymorphColor.strokeLight, lineWidth: 1)
        )
    }

    private func diffForeground(_ line: String) -> Color {
        if line.hasPrefix("+"), !line.hasPrefix("+++") { return MorphSyntaxPalette.diffAddFg }
        if line.hasPrefix("-"), !line.hasPrefix("---") { return MorphSyntaxPalette.diffRemoveFg }
        if line.hasPrefix("@@") || line.hasPrefix("diff --git") { return AnymorphColor.accessPlan }
        return AnymorphColor.fgSecondary
    }

    private func diffBackground(_ line: String) -> Color {
        if line.hasPrefix("+"), !line.hasPrefix("+++") { return MorphSyntaxPalette.diffAddBg }
        if line.hasPrefix("-"), !line.hasPrefix("---") { return MorphSyntaxPalette.diffRemoveBg }
        if line.hasPrefix("@@") { return AnymorphColor.bgSubtle }
        return .clear
    }
}

/// Notice: a floating capsule at the top of the window. It fades on its own, an error later than info, or closes from
/// its button. An Undo notice carries its button after the text.
public struct MorphNoticeToast: View {
    public let text: String
    public let isError: Bool
    /// A button after the text, such as Undo, with the shortcut that does the same beside its title.
    public let actionTitle: String?
    public let actionHint: String?
    public let onAction: (@MainActor () -> Void)?
    public let onClose: () -> Void

    public init(
        text: String,
        isError: Bool,
        actionTitle: String? = nil,
        actionHint: String? = nil,
        onAction: (@MainActor () -> Void)? = nil,
        onClose: @escaping () -> Void
    ) {
        self.text = text
        self.isError = isError
        self.actionTitle = actionTitle
        self.actionHint = actionHint
        self.onAction = onAction
        self.onClose = onClose
    }

    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.circle" : "checkmark.circle")
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(AnymorphColor.fgPrimary)
            Text(text)
                .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                .lineLimit(2)
            if let actionTitle, let onAction {
                MorphNoticeActionButton(title: actionTitle, hint: actionHint, action: onAction)
                    .accessibilityIdentifier("notice-action")
            }
            MorphNoticeCloseButton(action: onClose)
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 7)
        .morphFloatingGlass(.capsule, in: Capsule())
    }
}

private struct MorphNoticeActionButton: View {
    let title: String
    let hint: String?
    let action: @MainActor () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                    .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                if let hint {
                    Text(hint)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(Capsule().fill(hovered ? AnymorphColor.glassPillPressed : AnymorphColor.glassPillHover))
            .contentShape(Capsule())
        }
        .buttonStyle(.morphPlain)
        .onHover { hovered = $0 }
        .animation(AnymorphMotion.fast, value: hovered)
    }
}

private struct MorphNoticeCloseButton: View {
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(hovered ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                .frame(width: 20, height: 20)
                .background(Circle().fill(hovered ? AnymorphColor.glassPillHover : Color.clear))
                .contentShape(Circle())
        }
        .buttonStyle(.morphPlain)
        .onHover { hovered = $0 }
        .animation(AnymorphMotion.fast, value: hovered)
        .accessibilityLabel(L("Close"))
    }
}

// MARK: - 12. Settings Rows, Engine Identity & Quota Bars

/// Grok Bot's settings group: a gray caption over one filled block whose rows are split by inset hairlines.
public struct MorphSettingsGroup<Content: View, Accessory: View>: View {
    public let title: String
    public let footnote: String?
    private let accessory: Accessory
    private let content: Content

    public init(
        _ title: String,
        footnote: String? = nil,
        @ViewBuilder accessory: () -> Accessory = { EmptyView() },
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.footnote = footnote
        self.accessory = accessory()
        self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !title.isEmpty {
                HStack(alignment: .firstTextBaseline) {
                    Text(title)
                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgTertiary)
                    Spacer(minLength: 8)
                    accessory
                }
                .padding(.horizontal, 4)
            }

            Group(subviews: content) { subviews in
                VStack(spacing: 0) {
                    ForEach(subviews) { subview in
                        subview
                        if subview.id != subviews.last?.id {
                            Rectangle()
                                .fill(AnymorphColor.strokeBase)
                                .frame(height: 1)
                                .padding(.horizontal, 16)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .morphSurfaceBackground(in: RoundedRectangle(cornerRadius: AnymorphRadius.xxl, style: .continuous))

            if let footnote {
                Text(footnote)
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }
}

/// One settings row in Grok Bot's layout: optional leading icon, the title over a gray description, the control
/// at the end. On a narrow screen a wide control, such as a segment or two buttons, sits under the description.
public struct MorphSettingsRow<Leading: View, Trailing: View>: View {
    public let title: String
    public let detail: String?
    private let leading: Leading
    private let trailing: Trailing

    public init(
        _ title: String,
        detail: String? = nil,
        @ViewBuilder leading: () -> Leading = { EmptyView() },
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.detail = detail
        self.leading = leading()
        self.trailing = trailing()
    }

    /// The narrowest the description wraps to beside the control. The title keeps its whole width there, so a long
    /// title, or a description that would wrap narrower, moves the control under them.
    static var minLabelWidth: CGFloat { 150 }

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                leading
                label(besideControl: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                trailing
                    // The control keeps its full width; the description wraps in what is left.
                    .layoutPriority(1)
            }
            HStack(alignment: .top, spacing: 12) {
                leading
                VStack(alignment: .leading, spacing: 10) {
                    label(besideControl: false)
                    trailing
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(minHeight: 52)
    }

    private func label(besideControl: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                .lineLimit(1)
                .fixedSize(horizontal: besideControl, vertical: false)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: 0, idealWidth: besideControl ? Self.minLabelWidth : nil, maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// Grok Bot's popup button: the current choice and a chevron on the selected gray. It opens its choices as a system
/// `Menu` of `MorphMenuItem` rows. Settings rows and the scheduled task editor put their choices in it.
public struct MorphPopupButton<Items: View>: View {
    public let title: String
    public let brand: MorphBrand?
    public let disabled: Bool
    private let menuWidth: CGFloat
    private let name: String?
    private let items: () -> Items

    /// - Parameter name: The menu's accessibility identifier, which `MorphNativeMenus` and QA can open it by.
    public init(
        _ title: String,
        brand: MorphBrand? = nil,
        disabled: Bool = false,
        menuWidth: CGFloat = 220,
        name: String? = nil,
        @ViewBuilder items: @escaping () -> Items
    ) {
        self.title = title
        self.brand = brand
        self.disabled = disabled
        self.menuWidth = menuWidth
        self.name = name
        self.items = items
    }

    public var body: some View {
        Menu {
            items()
        } label: {
            MorphPopupButtonLabel(title, brand: brand, disabled: disabled)
        }
        .morphNativeMenuButton(name: name)
        .fixedSize()
        .disabled(disabled)
    }
}

/// The face of `MorphPopupButton`: its value and a chevron on a filled plate. A system menu of commands that sits
/// in a settings row, such as a messenger's Manage, wears it too.
public struct MorphPopupButtonLabel: View {
    public let title: String
    public var brand: MorphBrand?
    public var disabled: Bool

    public init(_ title: String, brand: MorphBrand? = nil, disabled: Bool = false) {
        self.title = title
        self.brand = brand
        self.disabled = disabled
    }

    public var body: some View {
        HStack(spacing: 6) {
            if let brand {
                MorphBrandMark(brand, size: 12, color: disabled ? AnymorphColor.fgDisabled : AnymorphColor.fgPrimary)
            }
            Text(title)
                .anymorphText(.footnote, weight: .emphasis, color: disabled ? AnymorphColor.fgDisabled : AnymorphColor.fgPrimary)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(disabled ? AnymorphColor.fgDisabled : AnymorphColor.fgTertiary)
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                .fill(disabled ? AnymorphColor.bgSubtle : AnymorphColor.bgSurface)
        )
        .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
    }
}

/// Logos of the AI engines and services Morph works with. They come from the asset catalog (`Brands`) as
/// one-color vector glyphs, so they take the ink of the text around them in both themes and never bring a
/// brand color into the monochrome screen.
public enum MorphBrand: String, CaseIterable, Sendable {
    case morph, openai, claude, gemini, deepseek, google, gmail, googleCalendar, slack, kakaotalk, naverworks, jandi, teams
    case github, linear
    case notion, figma, cloudflare, vercel, supabase, stripe, sentry, atlassian

    public var assetName: String { "brand-" + rawValue.lowercased() }

    /// The service's name, for a logo's tooltip and VoiceOver.
    public var displayName: String {
        switch self {
        case .morph: return L("Morph Code")
        case .openai: return "OpenAI"
        case .claude: return "Claude"
        case .gemini: return "Gemini"
        case .deepseek: return "DeepSeek"
        case .google: return "Google"
        case .gmail: return "Gmail"
        case .googleCalendar: return L("Google Calendar")
        case .slack: return "Slack"
        case .kakaotalk: return L("KakaoTalk")
        case .naverworks: return "NAVER WORKS"
        case .jandi: return L("JANDI")
        case .teams: return "Teams"
        case .github: return "GitHub"
        case .linear: return "Linear"
        case .notion: return "Notion"
        case .figma: return "Figma"
        case .cloudflare: return "Cloudflare"
        case .vercel: return "Vercel"
        case .supabase: return "Supabase"
        case .stripe: return "Stripe"
        case .sentry: return "Sentry"
        case .atlassian: return "Jira · Confluence"
        }
    }

    /// The logo behind a provider id from the server (engines, usage and connections); nil when there is none.
    public init?(provider: String) {
        switch provider.lowercased() {
        case "codex", "openai": self = .openai
        case "claude", "anthropic": self = .claude
        case "gemini", "antigravity", "agy": self = .gemini
        case "deepseek": self = .deepseek
        case "google": self = .google
        case "gmail": self = .gmail
        case "google_calendar", "googlecalendar", "calendar": self = .googleCalendar
        case "slack": self = .slack
        case "kakaotalk": self = .kakaotalk
        case "naverworks": self = .naverworks
        case "jandi": self = .jandi
        case "teams", "microsoft_teams", "msteams": self = .teams
        case "github": self = .github
        case "linear": self = .linear
        case "notion": self = .notion
        case "figma": self = .figma
        case "cloudflare": self = .cloudflare
        case "vercel": self = .vercel
        case "supabase": self = .supabase
        case "stripe": self = .stripe
        case "sentry": self = .sentry
        case "atlassian", "jira", "confluence": self = .atlassian
        case "morph": self = .morph
        default: return nil
        }
    }

    /// The logo behind a model id such as `gemini-4-neon-medium` or `claude-opus-5-5-high`.
    public init?(model: String) {
        let raw = model.lowercased()
        let id = raw.contains("/") ? String(raw.split(separator: "/", maxSplits: 1).last ?? Substring(raw)) : raw
        if id.hasPrefix("gemini") || raw.hasPrefix("agy/") {
            self = .gemini
        } else if id.hasPrefix("claude") || raw.hasPrefix("claude/") {
            self = .claude
        } else if id.hasPrefix("gpt") || id.hasPrefix("codex") || raw.hasPrefix("codex/") {
            self = .openai
        } else if id.hasPrefix("deepseek") || raw.hasPrefix("deepseek/") {
            self = .deepseek
        } else {
            return nil
        }
    }
}

/// A brand logo in one ink, sized by its square.
public struct MorphBrandMark: View {
    public let brand: MorphBrand
    public let size: CGFloat
    public let color: Color

    public init(_ brand: MorphBrand, size: CGFloat, color: Color = AnymorphColor.fgPrimary) {
        self.brand = brand
        self.size = size
        self.color = color
    }

    public var body: some View {
        if brand == .morph {
            AnymorphLogoMark(width: size, color: color)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        } else {
            Image(brand.assetName)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .foregroundStyle(color)
                .accessibilityHidden(true)
        }
    }
}

/// Icon for connections and engines: the service's logo in ink, or a symbol for the items without a brand. It
/// sits in a 28pt slot, an account avatar's size, so rows line up, and has no tile of its own: the gray settings
/// blocks, cards and headers it sits in are already a box. Each service keeps one icon everywhere.
public struct MorphServiceIcon: View {
    private enum Glyph {
        case symbol(String)
        case brand(MorphBrand)
    }

    private let glyph: Glyph

    public init(_ systemImage: String) {
        glyph = .symbol(systemImage)
    }

    public init(brand: MorphBrand) {
        glyph = .brand(brand)
    }

    public var body: some View {
        Group {
            switch glyph {
            case .brand(let brand):
                MorphBrandMark(brand, size: 17)
            case .symbol(let systemImage):
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgSecondary)
            }
        }
        .frame(width: 28, height: 28)
    }
}

public enum MorphEngine {
    /// The engine's or service's logo, or a chip for an engine Morph has no logo for.
    @MainActor
    public static func icon(for provider: String) -> MorphServiceIcon {
        if let brand = MorphBrand(provider: provider) {
            return MorphServiceIcon(brand: brand)
        }
        switch provider.lowercased() {
        case "notion": return MorphServiceIcon("doc.text")
        case "cloudflare": return MorphServiceIcon("cloud")
        case "figma": return MorphServiceIcon("square.on.circle")
        case "vercel": return MorphServiceIcon("triangle")
        case "supabase", "neon": return MorphServiceIcon("cylinder.split.1x2")
        case "sentry": return MorphServiceIcon("exclamationmark.shield")
        case "stripe", "paypal": return MorphServiceIcon("creditcard")
        case "atlassian", "asana", "monday": return MorphServiceIcon("checklist")
        case "posthog", "hubspot": return MorphServiceIcon("chart.bar")
        case "intercom": return MorphServiceIcon("bubble.left.and.bubble.right")
        case "canva", "webflow": return MorphServiceIcon("paintbrush")
        case "context7": return MorphServiceIcon("book.closed")
        default: return MorphServiceIcon("puzzlepiece.extension")
        }
    }

    public static func name(for provider: String) -> String {
        switch provider.lowercased() {
        case "codex", "openai": return "Codex"
        case "claude", "anthropic": return "Claude"
        case "gemini", "antigravity", "agy": return "Gemini"
        case "deepseek": return "DeepSeek"
        case "google": return "Google"
        case "slack": return "Slack"
        case "github": return "GitHub"
        case "linear": return "Linear"
        case "notion": return "Notion"
        case "cloudflare": return "Cloudflare"
        case "figma": return "Figma"
        case "vercel": return "Vercel"
        case "supabase": return "Supabase"
        case "sentry": return "Sentry"
        case "stripe": return "Stripe"
        case "atlassian": return "Jira · Confluence"
        case "posthog": return "PostHog"
        case "neon": return "Neon"
        case "intercom": return "Intercom"
        case "asana": return "Asana"
        case "hubspot": return "HubSpot"
        case "canva": return "Canva"
        case "webflow": return "Webflow"
        case "paypal": return "PayPal"
        case "monday": return "monday.com"
        case "context7": return "Context7"
        case "gmail": return "Gmail"
        case "kakaotalk": return L("KakaoTalk")
        case "jandi": return L("JANDI")
        case "teams", "microsoft_teams", "msteams": return "Teams"
        case "naverworks": return L("Naver Works")
        case "morph": return L("Morph Code")
        default: return provider
        }
    }
}

/// The customer channels the assistant reads and replies in. Each keeps one name and one mark everywhere; a
/// channel Morph has no logo for uses a speech symbol.
public enum MorphChannel {
    public static func name(for channel: String?) -> String {
        guard let channel, !channel.isEmpty else { return L("Customer Channel") }
        return MorphEngine.name(for: channel)
    }

    @MainActor
    public static func icon(for channel: String?) -> MorphServiceIcon {
        if let channel, let brand = MorphBrand(provider: channel) {
            return MorphServiceIcon(brand: brand)
        }
        return MorphServiceIcon("bubble.left.and.bubble.right")
    }

    /// The mark alone, in the ink of the surrounding text.
    @MainActor @ViewBuilder
    public static func mark(for channel: String?, size: CGFloat, color: Color = AnymorphColor.fgPrimary) -> some View {
        if let channel, let brand = MorphBrand(provider: channel) {
            MorphBrandMark(brand, size: size, color: color)
        } else {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: size * 0.72, weight: .medium))
                .foregroundStyle(color)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}

/// Progress (progress): a 4pt bar of remaining quota, primary ink over the base hairline.
public struct MorphQuotaBar: View {
    public let percent: Int
    public var width: CGFloat?

    public init(percent: Int, width: CGFloat? = nil) {
        self.percent = max(0, min(100, percent))
        self.width = width
    }

    public var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: AnymorphRadius.xxs, style: .continuous)
                    .fill(AnymorphColor.strokeBase)
                RoundedRectangle(cornerRadius: AnymorphRadius.xxs, style: .continuous)
                    .fill(AnymorphColor.fgPrimary)
                    .frame(width: geo.size.width * CGFloat(percent) / 100.0)
            }
        }
        .frame(width: width, height: 4)
    }
}

/// Compact circular progress ring of remaining quota (0...100), primary ink over the base hairline.
public struct MorphQuotaRing: View {
    public let percent: Int
    public var size: CGFloat
    public var lineWidth: CGFloat

    public init(percent: Int, size: CGFloat = 20, lineWidth: CGFloat = 2.5) {
        self.percent = max(0, min(100, percent))
        self.size = size
        self.lineWidth = lineWidth
    }

    public var body: some View {
        ZStack {
            Circle()
                .stroke(AnymorphColor.strokeBase, lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: CGFloat(percent) / 100.0)
                .stroke(
                    AnymorphColor.fgPrimary,
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Compact circular gauge paired with its window label (`5h`, `7d`), remaining percentage, and optional reset countdown.
public struct MorphQuotaRingMetric: View {
    public let label: String
    public let percent: Int
    public let resetText: String?
    public var ringSize: CGFloat
    public var compact: Bool

    public init(
        label: String,
        percent: Int,
        resetText: String? = nil,
        ringSize: CGFloat = 20,
        compact: Bool = false
    ) {
        self.label = label
        self.percent = max(0, min(100, percent))
        self.resetText = resetText
        self.ringSize = ringSize
        self.compact = compact
    }

    public var body: some View {
        let strokeWidth: CGFloat = ringSize <= 17 ? 2.2 : 2.5
        HStack(spacing: compact ? 4 : 5) {
            MorphQuotaRing(percent: percent, size: ringSize, lineWidth: strokeWidth)
            if compact || resetText != nil {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(label)
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        // Every reading takes the width of "100%", so metrics line up from row to row.
                        ZStack(alignment: .leading) {
                            Text("100%").hidden()
                            Text("\(percent)%")
                        }
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgPrimary, tabular: true)
                    }
                    .lineLimit(1)
                    if let resetText, !resetText.isEmpty {
                        Text(resetText)
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                            .lineLimit(1)
                    }
                }
                .frame(minWidth: compact ? 48 : nil, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text(label)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(1)
                    // Every reading takes the width of "100%", so metrics line up from row to row.
                    ZStack(alignment: .leading) {
                        Text("100%").hidden()
                        Text("\(percent)%")
                    }
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgPrimary, tabular: true)
                    .lineLimit(1)
                }
            }
        }
        // A tight row never shortens the reading to "100…".
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            resetText.map { L("%1$@ %2$@%% remaining, resets %3$@", label, percent, $0) } ?? L("%1$@ %2$@%% remaining", label, percent)
        )
    }
}


// MARK: - 13. Menu Bar Quota Row

public struct QuotaProgressBar: View {
    public let label: String
    public let percent: Int
    public let brand: MorphBrand?

    public init(label: String, percent: Int, brand: MorphBrand? = nil) {
        self.label = label
        self.percent = max(0, min(100, percent))
        self.brand = brand
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                HStack(spacing: 6) {
                    if let brand {
                        MorphBrandMark(brand, size: 13)
                    }
                    Text(label)
                        .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                }
                Spacer()
                Text(L("%@%% left", percent))
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgSecondary, tabular: true)
            }
            MorphQuotaBar(percent: percent)
        }
    }
}


// MARK: - 14. Grok Bot Layout (bubbles, round and pill buttons, count badge, tiles, sidebar rows)

/// A chat bubble in Grok Bot's two tones: the assistant's on the gray fill, the member's in ink.
public struct MorphBubbleModifier: ViewModifier {
    public let outgoing: Bool

    public func body(content: Content) -> some View {
        content
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.round, style: .continuous)
                    .fill(outgoing ? AnymorphColor.bubbleOutgoing : AnymorphColor.bubbleIncoming)
            )
    }
}

public extension View {
    /// Wraps the content in a chat bubble. On the member's side, set the text to `AnymorphColor.bubbleOutgoingText`.
    func morphBubble(outgoing: Bool) -> some View {
        modifier(MorphBubbleModifier(outgoing: outgoing))
    }
}

/// The assistant's bubble while it works: the Morph mascot morphing in its active state.
public struct MorphTypingBubble: View {
    public var state: MorphMascotState

    public init(state: MorphMascotState = .thinking) {
        self.state = state
    }

    public var body: some View {
        MorphMascotView(state: state, size: 22, tightCrop: true, blobColor: AnymorphColor.fgSecondary, eyeColor: AnymorphColor.bubbleIncoming)
            .frame(height: 20)
            .morphBubble(outgoing: false)
            .accessibilityLabel(L("Working.."))
    }
}

public enum MorphRoundButtonAppearance {
    /// The bare icon with a round plate on hover: window and pane headers.
    case plain
    /// A white disc lifted by a soft shadow: the iPhone chat header and the + beside the phone composer.
    case floating
    /// An outlined disc: the + inside the macOS composer.
    case outlined
}

/// Grok Bot's round icon buttons. Give the label an SF Symbol; the style sizes it to the disc.
public struct MorphRoundButtonStyle: ButtonStyle {
    public let diameter: CGFloat
    public let appearance: MorphRoundButtonAppearance
    public let isActive: Bool

    public init(diameter: CGFloat = 28, appearance: MorphRoundButtonAppearance = .plain, isActive: Bool = false) {
        self.diameter = diameter
        self.appearance = appearance
        self.isActive = isActive
    }

    public func makeBody(configuration: Configuration) -> some View {
        RoundButton(configuration: configuration, diameter: diameter, appearance: appearance, isActive: isActive)
    }

    private struct RoundButton: View {
        let configuration: Configuration
        let diameter: CGFloat
        let appearance: MorphRoundButtonAppearance
        let isActive: Bool
        @State private var hovered = false
        @Environment(\.isEnabled) private var isEnabled

        private var foreground: Color {
            guard isEnabled else { return AnymorphColor.fgDisabled }
            return (configuration.isPressed || hovered || isActive) ? AnymorphColor.fgPrimary : AnymorphColor.fgSecondary
        }

        var body: some View {
            let core = configuration.label
                .font(.system(size: (diameter * 0.44).rounded(), weight: .regular))
                .foregroundStyle(foreground)
                .frame(width: diameter, height: diameter)
            Group {
                if appearance == .floating {
                    core
                        .background(
                            Circle().fill(
                                configuration.isPressed
                                    ? AnymorphColor.glassPillPressed
                                    : (hovered ? AnymorphColor.glassPillHover : Color.clear)
                            )
                        )
                        .morphFloatingGlass(.control, in: Circle(), interactive: true)
                } else {
                    core
                        .background { plate }
                }
            }
            .contentShape(Circle())
            .scaleEffect(isEnabled && configuration.isPressed ? 0.94 : 1)
            .animation(AnymorphMotion.instant, value: configuration.isPressed)
            .animation(AnymorphMotion.fast, value: hovered)
            .onHover { hovered = $0 }
            .morphPointerCursor()
        }

        @ViewBuilder
        private var plate: some View {
            switch appearance {
            case .plain:
                Circle()
                    .fill(configuration.isPressed || hovered ? AnymorphColor.bgSurface : Color.clear)
                    .overlay(Circle().strokeBorder(configuration.isPressed ? AnymorphColor.strokeBase : .clear, lineWidth: 1))
            case .floating:
                EmptyView()
            case .outlined:
                Circle()
                    .fill(configuration.isPressed || hovered ? AnymorphColor.bgSurface : AnymorphColor.bgCard)
                    .overlay(Circle().strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
            }
        }
    }
}

public enum MorphPillProminence {
    /// The one action that does the thing: the ink capsule (승인).
    case primary
    /// Another action on a card: the gray capsule (보기, 열기).
    case secondary
    /// A quiet word beside the primary (반려, 수정 요청).
    case plain
}

/// Grok Bot's capsule buttons on chat cards and in the details pane.
public struct MorphPillButtonStyle: ButtonStyle {
    public let prominence: MorphPillProminence
    public let height: CGFloat

    public init(_ prominence: MorphPillProminence = .secondary, height: CGFloat = 28) {
        self.prominence = prominence
        self.height = height
    }

    public func makeBody(configuration: Configuration) -> some View {
        Pill(configuration: configuration, prominence: prominence, height: height)
    }

    private struct Pill: View {
        let configuration: Configuration
        let prominence: MorphPillProminence
        let height: CGFloat
        @State private var hovered = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(AnymorphFonts.font(.callout, weight: .emphasis))
                .lineLimit(1)
                .foregroundStyle(foreground)
                .padding(.horizontal, prominence == .plain ? 8 : 14)
                .frame(height: height)
                .background(Capsule().fill(background))
                .overlay(Capsule().strokeBorder(borderColor, lineWidth: 1))
                .contentShape(Capsule())
                .opacity(isEnabled && prominence == .primary && configuration.isPressed ? 0.85 : 1)
                .scaleEffect(isEnabled && configuration.isPressed ? 0.97 : 1)
                .animation(AnymorphMotion.instant, value: configuration.isPressed)
                .animation(AnymorphMotion.fast, value: hovered)
                .onHover { hovered = $0 }
                .morphPointerCursor()
        }

        private var background: Color {
            guard isEnabled else {
                switch prominence {
                case .primary: return AnymorphColor.bgDisabled
                case .secondary: return AnymorphColor.bgSubtle
                case .plain: return .clear
                }
            }
            switch prominence {
            case .primary: return AnymorphColor.bgInverse
            case .secondary: return configuration.isPressed ? AnymorphColor.bgSubtle : AnymorphColor.bgSurface
            case .plain: return hovered || configuration.isPressed ? AnymorphColor.bgSurface : .clear
            }
        }

        private var borderColor: Color {
            guard isEnabled, prominence == .secondary, hovered || configuration.isPressed else { return .clear }
            return AnymorphColor.strokeBase
        }

        private var foreground: Color {
            guard isEnabled else { return prominence == .primary ? AnymorphColor.bgBase : AnymorphColor.fgDisabled }
            switch prominence {
            case .primary: return AnymorphColor.fgInverse
            case .secondary: return AnymorphColor.fgPrimary
            case .plain: return hovered || configuration.isPressed ? AnymorphColor.fgPrimary : AnymorphColor.fgSecondary
            }
        }
    }
}

public extension View {
    func morphPill(_ prominence: MorphPillProminence = .secondary, height: CGFloat = 28) -> some View {
        buttonStyle(MorphPillButtonStyle(prominence, height: height))
            .modifier(MorphButtonFocus(radius: height / 2))
    }

    func morphRound(
        diameter: CGFloat = 28,
        _ appearance: MorphRoundButtonAppearance = .plain,
        isActive: Bool = false
    ) -> some View {
        buttonStyle(MorphRoundButtonStyle(diameter: diameter, appearance: appearance, isActive: isActive))
            .modifier(MorphButtonFocus(radius: diameter / 2, usesFill: appearance == .plain))
    }
}

/// A count in an ink capsule, such as the approvals waiting on the details button.
public struct MorphCountBadge: View {
    public let count: Int

    public init(_ count: Int) {
        self.count = count
    }

    public var body: some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(.system(size: AnymorphFonts.minimumLegibleSize, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(AnymorphColor.fgInverse)
            .padding(.horizontal, 4)
            .frame(minWidth: 16, minHeight: 16)
            .background(Capsule().fill(AnymorphColor.bgInverse))
    }
}

/// A rounded square holding an icon, for an icon that stands alone on the canvas, such as an empty state's. An icon
/// inside a pill, card, settings block, menu, header or list row is drawn without one, so boxes do not nest.
public struct MorphTileIcon: View {
    public let systemImage: String
    public let size: CGFloat

    public init(_ systemImage: String, size: CGFloat = 32) {
        self.systemImage = systemImage
        self.size = size
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: (size * 0.28).rounded(), style: .continuous)
        Image(systemName: systemImage)
            .font(.system(size: (size * 0.42).rounded(), weight: .regular))
            .foregroundStyle(AnymorphColor.fgSecondary)
            .frame(width: size, height: size)
            .background(shape.fill(AnymorphColor.bgCard))
            .overlay(shape.strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
    }
}

/// A quiet capsule for a leading bracket tag taken off a thread title (`[ENG-7603]`, `[MR-0005]`): the inline-code
/// fill without an outline and tertiary ink, a step under the title. It follows the title on the same line, so a tag
/// never takes a line of its own.
public struct MorphTitleTagPill: View {
    public let text: String
    @Environment(\.anymorphTextScale) private var textScale

    public init(_ text: String) {
        self.text = text
    }

    public var body: some View {
        let size = max(AnymorphFonts.minimumLegibleSize, (10 * textScale).rounded())
        Text(text)
            .font(.system(size: size, weight: AnymorphFontWeight.emphasis.swiftUIWeight))
            .monospacedDigit()
            .foregroundStyle(AnymorphColor.fgTertiary)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(AnymorphColor.bgInlineCode))
    }
}

/// Only renames animate. A draft, schedule or different thread must never inherit a pending title.
struct MorphThreadTitle<Label: View>: View {
    let title: String
    let threadId: String?
    @ViewBuilder let label: (String) -> Label

    var body: some View {
        if let threadId {
            RenamingTitle(title: title, label: label)
                .id(threadId)
                .transition(.identity)
        } else {
            label(title)
        }
    }

    private struct RenamingTitle: View {
        let title: String
        let label: (String) -> Label
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var displayed: String

        init(title: String, label: @escaping (String) -> Label) {
            self.title = title
            self.label = label
            _displayed = State(initialValue: title)
        }

        var body: some View {
            // Fade out before revealing the replacement, keeping the start of the line anchored.
            ZStack(alignment: .leading) {
                label(displayed)
                    .id(displayed)
                    .transition(reduceMotion ? .identity : .asymmetric(
                        insertion: .opacity.animation(AnymorphMotion.fast.delay(0.10)),
                        removal: .opacity.animation(AnymorphMotion.instant)
                    ))
            }
            .task(id: title) {
                guard title != displayed else { return }
                // The first request and generated name can arrive in the same burst.
                try? await Task.sleep(for: .milliseconds(140))
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : AnymorphMotion.submit) { displayed = title }
            }
        }
    }
}

struct MorphThreadHeaderTitle: View {
    let title: String
    let threadId: String?

    var body: some View {
        MorphThreadTitle(title: title, threadId: threadId) { name in
            Text(name)
                .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
                .lineLimit(1)
        }
        // Keep growing text clear of the adjacent menu buttons. Sidebar tag pills need their full width.
        .clipped()
    }
}

/// A Grok Bot sidebar row: a leading avatar or tile, the name with its time and a one-line preview underneath.
/// A status can end its line. The open row sits on the selected gray, a hovered one on the hover gray.
/// The name is regular (400), the way Finder and Mail list items; the selected gray, not a heavier weight, marks the
/// open row, so a column of names stays light enough to scan.
public struct MorphSidebarRow<Leading: View, Trailing: View, SubtitleLeading: View>: View {
    public let title: String
    /// Code rows show their title and bracket tags together, scoped to this conversation.
    public let threadId: String?
    public let subtitle: String?
    public let meta: String?
    public let isSelected: Bool
    /// When provided by a parent row that already tracks hover (e.g. `CodeThreadRow`), avoids registering a second
    /// redundant `.onHover` tracking area per row.
    public let externalHover: Bool?
    /// Space above and below the text: 8 by default, 6 in dense single-line lists such as Code's threads.
    public let verticalPadding: CGFloat
    /// Where the leading view sits against the text: centered on both lines for an avatar, or `.top` so a status
    /// glyph as tall as the title line stays on the title when a preview line follows.
    public let leadingAlignment: VerticalAlignment
    public let leadingSpacing: CGFloat
    public let titleScale: AnymorphTypeScale
    public let titleWeight: AnymorphFontWeight
    public let titleColor: Color
    /// When true, renders the subtitle at unscaled footnote size (`13pt`) so project metadata clearly steps down
    /// beneath `16pt` touch list titles.
    public let compactSubtitle: Bool
    public let action: () -> Void
    private let leading: Leading
    private let trailing: Trailing
    private let subtitleLeading: SubtitleLeading
    @State private var hovered = false

    public init(
        _ title: String,
        threadId: String? = nil,
        subtitle: String? = nil,
        meta: String? = nil,
        isSelected: Bool = false,
        externalHover: Bool? = nil,
        verticalPadding: CGFloat = 8,
        leadingAlignment: VerticalAlignment = .center,
        leadingSpacing: CGFloat = 10,
        titleScale: AnymorphTypeScale = .callout,
        titleWeight: AnymorphFontWeight = .base,
        titleColor: Color = AnymorphColor.fgPrimary,
        compactSubtitle: Bool = false,
        action: @escaping () -> Void,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing,
        @ViewBuilder subtitleLeading: () -> SubtitleLeading
    ) {
        self.title = title
        self.threadId = threadId
        self.subtitle = subtitle
        self.meta = meta
        self.isSelected = isSelected
        self.externalHover = externalHover
        self.verticalPadding = verticalPadding
        self.leadingAlignment = leadingAlignment
        self.leadingSpacing = leadingSpacing
        self.titleScale = titleScale
        self.titleWeight = titleWeight
        self.titleColor = titleColor
        self.compactSubtitle = compactSubtitle
        self.action = action
        self.leading = leading()
        self.trailing = trailing()
        self.subtitleLeading = subtitleLeading()
    }

    public var body: some View {
        let effectiveHovered = externalHover ?? hovered
        let rowButton = Button(action: action) {
            HStack(alignment: leadingAlignment, spacing: leadingSpacing) {
                leading
                VStack(alignment: .leading, spacing: compactSubtitle ? 3 : 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if let threadId {
                            MorphThreadTitle(title: title, threadId: threadId) { name in
                                let parts = CodeThreadTitleParts.parse(name)
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(parts.body)
                                        .anymorphText(titleScale, weight: titleWeight, color: titleColor)
                                        .lineLimit(1)
                                    ForEach(Array(parts.tags.enumerated()), id: \.offset) { _, tag in
                                        MorphTitleTagPill(tag)
                                            .fixedSize()
                                            .layoutPriority(1)
                                            .alignmentGuide(.firstTextBaseline) { $0[.firstTextBaseline] + $0.height * 0.1 }
                                    }
                                }
                            }
                        } else {
                            Text(title)
                                .anymorphText(titleScale, weight: titleWeight, color: titleColor)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if let meta, !meta.isEmpty {
                            Text(meta)
                                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                                .lineLimit(1)
                        }
                        trailing
                    }
                    if let subtitle, !subtitle.isEmpty {
                        if SubtitleLeading.self == EmptyView.self {
                            subtitleLabel(subtitle)
                        } else {
                            HStack(alignment: .center, spacing: 5) {
                                subtitleLeading
                                subtitleLabel(subtitle)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                    .fill(isSelected ? AnymorphColor.sidebarSelected : (effectiveHovered ? AnymorphColor.sidebarHover : Color.clear))
            )
            .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
        }
        .buttonStyle(.morphPlain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])

        if externalHover == nil {
            rowButton.onHover { isInside in
                if hovered != isInside {
                    hovered = isInside
                }
            }
        } else {
            rowButton
        }
    }

    @ViewBuilder
    private func subtitleLabel(_ text: String) -> some View {
        if compactSubtitle {
            Text(text)
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                .environment(\.anymorphTextScale, 1)
                .lineLimit(1)
        } else {
            Text(text)
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                .lineLimit(1)
        }
    }
}

extension MorphSidebarRow where SubtitleLeading == EmptyView {
    public init(
        _ title: String,
        threadId: String? = nil,
        subtitle: String? = nil,
        meta: String? = nil,
        isSelected: Bool = false,
        externalHover: Bool? = nil,
        verticalPadding: CGFloat = 8,
        leadingAlignment: VerticalAlignment = .center,
        leadingSpacing: CGFloat = 10,
        titleScale: AnymorphTypeScale = .callout,
        titleWeight: AnymorphFontWeight = .base,
        titleColor: Color = AnymorphColor.fgPrimary,
        compactSubtitle: Bool = false,
        action: @escaping () -> Void,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.init(
            title,
            threadId: threadId,
            subtitle: subtitle,
            meta: meta,
            isSelected: isSelected,
            externalHover: externalHover,
            verticalPadding: verticalPadding,
            leadingAlignment: leadingAlignment,
            leadingSpacing: leadingSpacing,
            titleScale: titleScale,
            titleWeight: titleWeight,
            titleColor: titleColor,
            compactSubtitle: compactSubtitle,
            action: action,
            leading: leading,
            trailing: trailing,
            subtitleLeading: { EmptyView() }
        )
    }
}

extension MorphSidebarRow where Trailing == EmptyView, SubtitleLeading == EmptyView {
    /// A row with only its leading avatar or tile.
    public init(
        _ title: String,
        subtitle: String? = nil,
        meta: String? = nil,
        isSelected: Bool = false,
        externalHover: Bool? = nil,
        verticalPadding: CGFloat = 8,
        leadingAlignment: VerticalAlignment = .center,
        action: @escaping () -> Void,
        @ViewBuilder leading: () -> Leading
    ) {
        self.init(
            title,
            subtitle: subtitle,
            meta: meta,
            isSelected: isSelected,
            externalHover: externalHover,
            verticalPadding: verticalPadding,
            leadingAlignment: leadingAlignment,
            action: action,
            leading: leading,
            trailing: { EmptyView() },
            subtitleLeading: { EmptyView() }
        )
    }
}

#if os(macOS)
/// AppKit container placing an sRGB white veil directly above `NSVisualEffectView` in the same AppKit subview hierarchy
/// so the tint never loses z-order against `NSViewRepresentable` inside a SwiftUI `ZStack`.
private final class MorphMacVibrantBackdropNSView: NSView {
    let effectView = NSVisualEffectView()
    let tintView = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        effectView.autoresizingMask = [.width, .height]
        effectView.frame = bounds
        tintView.wantsLayer = true
        tintView.autoresizingMask = [.width, .height]
        tintView.frame = bounds
        addSubview(effectView)
        addSubview(tintView, positioned: .above, relativeTo: effectView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        effectView.frame = bounds
        tintView.frame = bounds
    }
}

private struct MorphMacVibrancyView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .popover
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var state: NSVisualEffectView.State = .active
    var whiteTintOpacity: Double = 0.0
    var aquaLightOnly: Bool = true

    func makeNSView(context: Context) -> MorphMacVibrantBackdropNSView {
        let view = MorphMacVibrantBackdropNSView()
        apply(to: view)
        return view
    }

    func updateNSView(_ nsView: MorphMacVibrantBackdropNSView, context: Context) {
        apply(to: nsView)
    }

    private func apply(to container: MorphMacVibrantBackdropNSView) {
        let effect = container.effectView
        if effect.material != material { effect.material = material }
        if effect.blendingMode != blendingMode { effect.blendingMode = blendingMode }
        if effect.state != state { effect.state = state }
        if aquaLightOnly {
            let aqua = NSAppearance(named: .aqua)
            if effect.appearance != aqua { effect.appearance = aqua }
        }
        let clamped = CGFloat(min(1.0, max(0.0, whiteTintOpacity)))
        container.tintView.layer?.backgroundColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: clamped).cgColor
    }
}
#endif

/// Sidebar backdrop: behind-window macOS vibrancy veiled in high-key white (~90% effective white glass) in light mode,
/// opaque off-white when Reduce Transparency is on, and the pure black canvas in dark mode.
public struct MorphSidebarBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init() {}

    public var body: some View {
        let style = MorphSidebarStyle.resolved(isDark: colorScheme == .dark)
        #if os(macOS)
        if style.shouldUseVibrancy(reduceTransparency: reduceTransparency) {
            MorphMacVibrancyView(whiteTintOpacity: style.vibrancyWhiteTintOpacity)
                .ignoresSafeArea()
        } else {
            AnymorphColor.color(style.reducedTransparencyBackground)
                .ignoresSafeArea()
        }
        #else
        AnymorphColor.color(style.opaqueBackground)
            .ignoresSafeArea()
        #endif
    }
}

// MARK: - Translucent Surface & Floating Liquid Glass Surfaces

public extension View {
    /// Applies the translucent `bgSurface` fill, adding a frosted backdrop blur (or an opaque `bgBase` + `bgSurface`
    /// fallback under Reduce Transparency) when `overlapsContent` is true so scrolling or underlying content never
    /// bleeds sharply through the 10% surface tint.
    func morphSurfaceBackground<S: Shape>(
        in shape: S,
        overlapsContent: Bool = false
    ) -> some View {
        modifier(MorphSurfaceBackgroundModifier(shape: shape, overlapsContent: overlapsContent))
    }

    /// Embeds a floating control, capsule bar, popover, or media button in native Liquid Glass on macOS 26+ /
    /// iOS 26+, falling back to translucent material on older OSes and an opaque plate when Reduce Transparency is on.
    func morphFloatingGlass<S: InsettableShape>(
        _ variant: MorphFloatingGlassStyle.Variant = .capsule,
        in shape: S,
        interactive: Bool? = nil
    ) -> some View {
        modifier(MorphFloatingGlassModifier(variant: variant, shape: shape, interactive: interactive))
    }
}

private struct MorphSurfaceBackgroundModifier<S: Shape>: ViewModifier {
    let shape: S
    let overlapsContent: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let backing = MorphChromeStyle.resolveSurfaceBacking(
            overlapsContent: overlapsContent,
            reduceTransparency: reduceTransparency
        )
        let veilOpacity = MorphChromeStyle.surfaceBlurCanvasVeilOpacity(isDark: colorScheme == .dark)
        content.background {
            switch backing {
            case .translucentSurface:
                shape.fill(AnymorphColor.bgSurface)
            case .blurredSurface:
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(AnymorphColor.bgBase.opacity(veilOpacity))
                    shape.fill(AnymorphColor.bgSurface)
                }
            case .opaqueSurface:
                ZStack {
                    shape.fill(AnymorphColor.bgBase)
                    shape.fill(AnymorphColor.bgSurface)
                }
            }
        }
    }
}

private struct MorphFloatingGlassModifier<S: InsettableShape>: ViewModifier {
    let variant: MorphFloatingGlassStyle.Variant
    let shape: S
    let interactive: Bool?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var isInteractive: Bool {
        interactive ?? MorphFloatingGlassStyle.usesInteractiveGlass(for: variant)
    }

    private var isClear: Bool {
        MorphFloatingGlassStyle.usesClearGlass(for: variant)
    }

    private var shadowMetrics: (radius: CGFloat, y: CGFloat) {
        switch variant {
        case .control: return (8, 2)
        case .capsule: return (10, 3)
        case .popover: return (14, 4)
        case .mediaControl: return (8, 2)
        }
    }

    func body(content: Content) -> some View {
        let style = MorphFloatingGlassStyle.resolved(isDark: colorScheme == .dark)
        #if compiler(>=6.2)
        if #available(macOS 26.0, iOS 26.0, *) {
            switch MorphFloatingGlassStyle.resolveBacking(supportsNativeLiquidGlass: true, reduceTransparency: reduceTransparency) {
            case .nativeLiquidGlass:
                let base: Glass = isClear ? .clear : .regular
                let glass: Glass = isInteractive ? base.interactive() : base
                let wash = style.nativeSurfaceWash(for: variant)
                if let softening = style.nativeEdgeSoftening(for: variant) {
                    let shadow = shadowMetrics
                    content
                        .background {
                            if let wash {
                                shape.fill(AnymorphColor.color(wash))
                            }
                        }
                        .glassEffect(glass, in: shape)
                        .overlay {
                            shape
                                .strokeBorder(
                                    AnymorphColor.color(softening.edgeVeil),
                                    lineWidth: CGFloat(softening.edgeVeilLineWidth)
                                )
                                .allowsHitTesting(false)
                        }
                        .clipShape(shape)
                        .overlay {
                            shape
                                .strokeBorder(
                                    AnymorphColor.color(softening.stroke),
                                    lineWidth: CGFloat(softening.strokeLineWidth)
                                )
                                .allowsHitTesting(false)
                        }
                        .shadow(
                            color: Color.black.opacity(softening.shadowOpacity),
                            radius: shadow.radius,
                            x: 0,
                            y: shadow.y
                        )
                } else {
                    content
                        .background {
                            if let wash {
                                shape.fill(AnymorphColor.color(wash))
                            }
                        }
                        .glassEffect(glass, in: shape)
                }
            case .vibrancyMaterial:
                vibrancyFallback(content, style: style)
            case .opaqueFallback:
                opaqueFallback(content, style: style)
            }
        } else {
            legacyBody(content, style: style)
        }
        #else
        legacyBody(content, style: style)
        #endif
    }

    @ViewBuilder
    private func legacyBody(_ content: Content, style: MorphFloatingGlassStyle) -> some View {
        switch MorphFloatingGlassStyle.resolveBacking(supportsNativeLiquidGlass: false, reduceTransparency: reduceTransparency) {
        case .nativeLiquidGlass, .vibrancyMaterial:
            vibrancyFallback(content, style: style)
        case .opaqueFallback:
            opaqueFallback(content, style: style)
        }
    }

    @ViewBuilder
    private func vibrancyFallback(_ content: Content, style: MorphFloatingGlassStyle) -> some View {
        let shadow = shadowMetrics
        if variant == .mediaControl {
            content
                .background(shape.fill(AnymorphColor.color(style.mediaFallbackFill)))
                .clipShape(shape)
                .overlay(shape.strokeBorder(AnymorphColor.color(style.mediaFallbackStroke), lineWidth: 0.75))
        } else {
            content
                .background {
                    shape
                        .fill(.regularMaterial)
                        .overlay(shape.fill(AnymorphColor.color(style.fallbackTint)))
                        .shadow(
                            color: Color.black.opacity(style.fallbackShadowOpacity),
                            radius: shadow.radius,
                            x: 0,
                            y: shadow.y
                        )
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(AnymorphColor.color(style.fallbackStroke), lineWidth: 0.75))
        }
    }

    @ViewBuilder
    private func opaqueFallback(_ content: Content, style: MorphFloatingGlassStyle) -> some View {
        let shadow = shadowMetrics
        if variant == .mediaControl {
            content
                .background(shape.fill(AnymorphColor.mediaChipFill))
                .clipShape(shape)
                .overlay(shape.strokeBorder(AnymorphColor.mediaChipStroke, lineWidth: 1))
        } else {
            content
                .background {
                    shape
                        .fill(AnymorphColor.color(style.reducedTransparencySurface))
                        .shadow(
                            color: Color.black.opacity(style.fallbackShadowOpacity),
                            radius: shadow.radius,
                            x: 0,
                            y: shadow.y
                        )
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(AnymorphColor.color(style.reducedTransparencyStroke), lineWidth: 1))
        }
    }
}

#if os(macOS)
private final class MorphMacGlassPassThroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class MorphMacGlassContentWrapperView: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// AppKit container that hosts a child view inside native `NSGlassEffectView` on macOS 26+, falling back to
/// `NSVisualEffectView(.popover)` on macOS 15 and an opaque high-contrast plate when Reduce Transparency is enabled.
/// Used by borderless floating panels (`MorphDropdownPanel`) so behind-panel content
/// refracts cleanly through the panel's rounded contour.
@MainActor
final class MorphMacGlassContainerView: NSView {
    private let innerContentView: NSView
    private let fixedCornerRadius: CGFloat
    private let isCapsule: Bool
    private let isInteractive: Bool

    var onShadowMetricsChanged: (() -> Void)?

    private var appliedBacking: MorphFloatingGlassStyle.Backing?
    private var lastReportedShadowInset: CGFloat?
    private let shadowHostView = MorphMacGlassPassThroughView()
    private let shadowLayer = CALayer()
    private let cardContainerView = MorphMacGlassContentWrapperView()
    private var backingView: NSView?
    private var backdropEffectView: NSVisualEffectView?
    private var fallbackTintView: NSView?
    private var glassContentWrapper: NSView?
    private var innerWashView: NSView?
    private var edgeVeilView: MorphMacGlassPassThroughView?
    private var borderStrokeView: MorphMacGlassPassThroughView?
    private nonisolated(unsafe) var accessibilityObserver: NSObjectProtocol?

    init(
        contentView: NSView,
        cornerRadius: CGFloat = CGFloat(MorphFloatingGlassStyle.light.popoverCornerRadius),
        isCapsule: Bool = false,
        isInteractive: Bool = false
    ) {
        self.innerContentView = contentView
        self.fixedCornerRadius = cornerRadius
        self.isCapsule = isCapsule
        self.isInteractive = isInteractive
        let intrinsic = contentView.intrinsicContentSize
        let initialSize = NSSize(width: max(0, intrinsic.width), height: max(0, intrinsic.height))
        super.init(frame: NSRect(origin: .zero, size: initialSize))
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        shadowHostView.wantsLayer = true
        shadowHostView.layer?.backgroundColor = NSColor.clear.cgColor
        shadowHostView.layer?.masksToBounds = false
        shadowHostView.layer?.addSublayer(shadowLayer)
        addSubview(shadowHostView)

        cardContainerView.wantsLayer = true
        cardContainerView.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(cardContainerView, positioned: .above, relativeTo: shadowHostView)

        rebuildBackingIfNeeded(force: true)
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.rebuildBackingIfNeeded(force: false)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
        }
    }

    private func resolvedStyle() -> MorphFloatingGlassStyle {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return MorphFloatingGlassStyle.resolved(isDark: isDark)
    }

    var currentShadowInset: CGFloat {
        let backing = appliedBacking ?? currentBacking()
        return CGFloat(resolvedStyle().panelShadowInset(for: backing))
    }

    var usesNativeWindowShadow: Bool {
        currentShadowInset <= 0.01
    }

    var cardBounds: NSRect {
        let inset = currentShadowInset
        let rect = bounds.insetBy(dx: inset, dy: inset)
        return NSRect(
            x: rect.origin.x,
            y: rect.origin.y,
            width: max(0, rect.width),
            height: max(0, rect.height)
        )
    }

    override var intrinsicContentSize: NSSize {
        let inner = innerContentView.intrinsicContentSize
        let inset = currentShadowInset
        return NSSize(
            width: inner.width == NSView.noIntrinsicMetric ? NSView.noIntrinsicMetric : inner.width + inset * 2,
            height: inner.height == NSView.noIntrinsicMetric ? NSView.noIntrinsicMetric : inner.height + inset * 2
        )
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard cardBounds.contains(local) else { return nil }
        return super.hitTest(point)
    }

    private var resolvedCornerRadius: CGFloat {
        isCapsule ? max(0, cardBounds.height / 2) : fixedCornerRadius
    }

    private func currentBacking() -> MorphFloatingGlassStyle.Backing {
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            return MorphFloatingGlassStyle.resolveBacking(supportsNativeLiquidGlass: true, reduceTransparency: reduceTransparency)
        }
        #endif
        return MorphFloatingGlassStyle.resolveBacking(supportsNativeLiquidGlass: false, reduceTransparency: reduceTransparency)
    }

    func rebuildBackingIfNeeded(force: Bool = false) {
        let next = currentBacking()
        guard force || next != appliedBacking else {
            syncGeometryAndColors()
            return
        }
        appliedBacking = next

        innerContentView.removeFromSuperview()
        backingView?.removeFromSuperview()
        backdropEffectView?.removeFromSuperview()
        fallbackTintView?.removeFromSuperview()
        glassContentWrapper?.removeFromSuperview()
        innerWashView?.removeFromSuperview()
        edgeVeilView?.removeFromSuperview()
        borderStrokeView?.removeFromSuperview()
        backingView = nil
        backdropEffectView = nil
        fallbackTintView = nil
        glassContentWrapper = nil
        innerWashView = nil
        edgeVeilView = nil
        borderStrokeView = nil

        let cardRect = cardBounds
        cardContainerView.frame = cardRect
        let localBounds = cardContainerView.bounds

        switch next {
        case .nativeLiquidGlass:
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                // `NSGlassEffectView` samples in-window views behind it; in a standalone borderless `NSPanel`,
                // layering behind-window `.popover` vibrancy + bright veil behind the glass and a high-key white
                // wash inside `glass.contentView` keeps light-mode menus luminous frosted white matching Overview.
                let backdrop = NSVisualEffectView(frame: localBounds)
                backdrop.material = .popover
                backdrop.blendingMode = .behindWindow
                backdrop.state = .active
                backdrop.wantsLayer = true
                backdrop.layer?.masksToBounds = true
                backdrop.autoresizingMask = [.width, .height]
                cardContainerView.addSubview(backdrop)

                let veil = NSView(frame: localBounds)
                veil.wantsLayer = true
                veil.layer?.masksToBounds = true
                veil.autoresizingMask = [.width, .height]
                cardContainerView.addSubview(veil, positioned: .above, relativeTo: backdrop)

                let glass = NSGlassEffectView(frame: localBounds)
                glass.style = .regular
                glass.cornerRadius = resolvedCornerRadius
                glass.autoresizingMask = [.width, .height]
                #if compiler(>=6.4)
                if #available(macOS 27.0, *) {
                    glass.effectIsInteractive = isInteractive
                }
                #endif

                let wrapper = MorphMacGlassContentWrapperView(frame: glass.bounds)
                wrapper.wantsLayer = true
                wrapper.layer?.masksToBounds = true
                wrapper.autoresizingMask = [.width, .height]

                let wash = MorphMacGlassPassThroughView(frame: wrapper.bounds)
                wash.wantsLayer = true
                wash.autoresizingMask = [.width, .height]
                wrapper.addSubview(wash)

                innerContentView.frame = wrapper.bounds
                innerContentView.autoresizingMask = [.width, .height]
                wrapper.addSubview(innerContentView, positioned: .above, relativeTo: wash)

                glass.contentView = wrapper
                cardContainerView.addSubview(glass, positioned: .above, relativeTo: veil)

                let edgeVeil = MorphMacGlassPassThroughView(frame: localBounds)
                edgeVeil.wantsLayer = true
                edgeVeil.autoresizingMask = [.width, .height]
                cardContainerView.addSubview(edgeVeil, positioned: .above, relativeTo: glass)

                let stroke = MorphMacGlassPassThroughView(frame: localBounds)
                stroke.wantsLayer = true
                stroke.autoresizingMask = [.width, .height]
                cardContainerView.addSubview(stroke, positioned: .above, relativeTo: edgeVeil)

                backdropEffectView = backdrop
                fallbackTintView = veil
                glassContentWrapper = wrapper
                innerWashView = wash
                edgeVeilView = edgeVeil
                borderStrokeView = stroke
                backingView = glass
                syncGeometryAndColors()
                return
            }
            #endif
            installVibrancyBacking()

        case .vibrancyMaterial:
            installVibrancyBacking()

        case .opaqueFallback:
            let plate = NSView(frame: localBounds)
            plate.wantsLayer = true
            plate.autoresizingMask = [.width, .height]
            innerContentView.frame = plate.bounds
            innerContentView.autoresizingMask = [.width, .height]
            plate.addSubview(innerContentView)
            cardContainerView.addSubview(plate)
            backingView = plate
            syncGeometryAndColors()
        }
    }

    private func installVibrancyBacking() {
        let localBounds = cardContainerView.bounds
        let effect = NSVisualEffectView(frame: localBounds)
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.masksToBounds = true
        effect.autoresizingMask = [.width, .height]

        let tint = NSView(frame: effect.bounds)
        tint.wantsLayer = true
        tint.autoresizingMask = [.width, .height]
        effect.addSubview(tint)

        innerContentView.frame = effect.bounds
        innerContentView.autoresizingMask = [.width, .height]
        effect.addSubview(innerContentView, positioned: .above, relativeTo: tint)

        cardContainerView.addSubview(effect)
        backingView = effect
        fallbackTintView = tint
        syncGeometryAndColors()
    }

    override func layout() {
        super.layout()
        shadowHostView.frame = bounds
        let cardRect = cardBounds
        cardContainerView.frame = cardRect
        let localBounds = cardContainerView.bounds
        backdropEffectView?.frame = localBounds
        backingView?.frame = localBounds
        fallbackTintView?.frame = localBounds
        glassContentWrapper?.frame = localBounds
        innerWashView?.frame = localBounds
        edgeVeilView?.frame = localBounds
        borderStrokeView?.frame = localBounds
        innerContentView.frame = localBounds
        syncGeometryAndColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        syncGeometryAndColors()
    }

    private func syncGeometryAndColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let style = MorphFloatingGlassStyle.resolved(isDark: isDark)
        let backing = appliedBacking ?? currentBacking()
        let shadowInset = CGFloat(style.panelShadowInset(for: backing))
        let cardRect = cardBounds
        let radius = resolvedCornerRadius

        if cardContainerView.frame != cardRect {
            cardContainerView.frame = cardRect
            let localBounds = cardContainerView.bounds
            backdropEffectView?.frame = localBounds
            backingView?.frame = localBounds
            fallbackTintView?.frame = localBounds
            glassContentWrapper?.frame = localBounds
            innerWashView?.frame = localBounds
            edgeVeilView?.frame = localBounds
            borderStrokeView?.frame = localBounds
            innerContentView.frame = localBounds
        }

        let softening = style.nativeEdgeSoftening(for: .popover)
        cardContainerView.layer?.cornerRadius = radius
        cardContainerView.layer?.cornerCurve = .continuous
        cardContainerView.layer?.masksToBounds = softening != nil && backing != .opaqueFallback

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if shadowInset > 0.01, let softening, cardRect.width > 0.5, cardRect.height > 0.5 {
            let clampedRadius = min(radius, cardRect.width / 2, cardRect.height / 2)
            shadowLayer.isHidden = false
            shadowLayer.frame = cardRect
            shadowLayer.backgroundColor = NSColor.white.withAlphaComponent(0.01).cgColor
            shadowLayer.cornerRadius = clampedRadius
            shadowLayer.cornerCurve = .continuous
            shadowLayer.shadowColor = NSColor.black.cgColor
            shadowLayer.shadowOpacity = Float(backing == .nativeLiquidGlass ? softening.shadowOpacity : style.fallbackShadowOpacity)
            shadowLayer.shadowRadius = 12
            shadowLayer.shadowOffset = CGSize(width: 0, height: -4)
            shadowLayer.shadowPath = CGPath(
                roundedRect: CGRect(origin: .zero, size: cardRect.size),
                cornerWidth: clampedRadius,
                cornerHeight: clampedRadius,
                transform: nil
            )
        } else {
            shadowLayer.isHidden = true
            shadowLayer.shadowOpacity = 0
            shadowLayer.shadowPath = nil
        }
        CATransaction.commit()

        switch appliedBacking {
        case .nativeLiquidGlass:
            #if compiler(>=6.2)
            if #available(macOS 26.0, *), let glass = backingView as? NSGlassEffectView {
                let targetAppearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
                if abs(glass.cornerRadius - radius) > 0.01 {
                    glass.cornerRadius = radius
                }
                glass.appearance = targetAppearance
                glass.tintColor = nil
                if let backdrop = backdropEffectView {
                    backdrop.appearance = targetAppearance
                    backdrop.layer?.cornerRadius = radius
                    backdrop.layer?.cornerCurve = .continuous
                    backdrop.layer?.masksToBounds = true
                }
                if let veil = fallbackTintView {
                    veil.layer?.cornerRadius = radius
                    veil.layer?.cornerCurve = .continuous
                    veil.layer?.masksToBounds = true
                    veil.layer?.backgroundColor = AnymorphColor.nsColor(style.nativePanelTint).cgColor
                }
                if let wrapper = glassContentWrapper {
                    wrapper.layer?.cornerRadius = radius
                    wrapper.layer?.cornerCurve = .continuous
                    wrapper.layer?.masksToBounds = true
                }
                if let wash = innerWashView {
                    if let spec = style.nativeSurfaceWash(for: .popover) {
                        wash.layer?.backgroundColor = AnymorphColor.nsColor(spec).cgColor
                    } else {
                        wash.layer?.backgroundColor = NSColor.clear.cgColor
                    }
                }
                if let edgeVeil = edgeVeilView {
                    edgeVeil.layer?.cornerRadius = radius
                    edgeVeil.layer?.cornerCurve = .continuous
                    if let softening {
                        edgeVeil.isHidden = false
                        edgeVeil.layer?.borderWidth = CGFloat(softening.edgeVeilLineWidth)
                        edgeVeil.layer?.borderColor = AnymorphColor.nsColor(softening.edgeVeil).cgColor
                    } else {
                        edgeVeil.isHidden = true
                        edgeVeil.layer?.borderWidth = 0
                    }
                }
                if let stroke = borderStrokeView {
                    stroke.layer?.cornerRadius = radius
                    stroke.layer?.cornerCurve = .continuous
                    if let softening {
                        stroke.isHidden = false
                        stroke.layer?.borderWidth = CGFloat(softening.strokeLineWidth)
                        stroke.layer?.borderColor = AnymorphColor.nsColor(softening.stroke).cgColor
                    } else {
                        stroke.isHidden = true
                        stroke.layer?.borderWidth = 0
                    }
                }
            }
            #else
            break
            #endif
        case .vibrancyMaterial:
            if let effect = backingView {
                effect.layer?.cornerRadius = radius
                effect.layer?.cornerCurve = .continuous
                effect.layer?.masksToBounds = true
                effect.layer?.borderWidth = 1
                effect.layer?.borderColor = AnymorphColor.nsColor(style.fallbackStroke).cgColor
            }
            fallbackTintView?.layer?.backgroundColor = AnymorphColor.nsColor(style.fallbackTint).cgColor
        case .opaqueFallback:
            if let plate = backingView {
                plate.layer?.cornerRadius = radius
                plate.layer?.cornerCurve = .continuous
                plate.layer?.masksToBounds = true
                plate.layer?.backgroundColor = AnymorphColor.nsColor(style.reducedTransparencySurface).cgColor
                plate.layer?.borderWidth = 1
                plate.layer?.borderColor = AnymorphColor.nsColor(style.reducedTransparencyStroke).cgColor
            }
        case nil:
            break
        }

        if let previous = lastReportedShadowInset, abs(previous - shadowInset) > 0.01 {
            lastReportedShadowInset = shadowInset
            onShadowMetricsChanged?()
        } else if lastReportedShadowInset == nil {
            lastReportedShadowInset = shadowInset
        }
    }
}
#endif

