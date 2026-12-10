import SwiftUI
import CryptoKit
import ImageIO
import WebKit
import MorphCore
#if os(macOS)
import AppKit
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
    public static let fgTertiary = dynamic(lightHex: 0x161616, lightAlpha: 0.56, darkHex: 0xFAFAFA, darkAlpha: 0.56)
    public static let fgQuaternary = dynamic(lightHex: 0x161616, lightAlpha: 0.36, darkHex: 0xFAFAFA, darkAlpha: 0.36)
    public static let fgDisabled = dynamic(lightHex: 0x161616, lightAlpha: 0.24, darkHex: 0xFAFAFA, darkAlpha: 0.24)
    public static let fgInverse = dynamic(lightHex: 0xFAFAFA, darkHex: 0x161616)
    /// Clickable file path references and web links inside Markdown answers.
    public static let fgLink = dynamic(lightHex: 0x0369A1, darkHex: 0x5CC8E6)

    // Inline code chips inside Markdown answers.
    public static let bgInlineCode = dynamic(lightHex: 0x161616, lightAlpha: 0.06, darkHex: 0xFAFAFA, darkAlpha: 0.10)
    public static let strokeInlineCode = dynamic(lightHex: 0x161616, lightAlpha: 0.04, darkHex: 0xFAFAFA, darkAlpha: 0.06)

    // Strokes (stroke.*)
    public static let strokeLight = dynamic(lightHex: 0xA4A4A4, lightAlpha: 0.10, darkHex: 0xA4A4A4, darkAlpha: 0.10)
    public static let strokeBase = dynamic(lightHex: 0xA4A4A4, lightAlpha: 0.20, darkHex: 0xA4A4A4, darkAlpha: 0.15)
    public static let strokeElevated = dynamic(lightHex: 0xA4A4A4, lightAlpha: 0.20, darkHex: 0xA4A4A4, darkAlpha: 0.05)
    public static let strokeStrong = dynamic(lightHex: 0x161616, lightAlpha: 0.72, darkHex: 0xFAFAFA, darkAlpha: 0.72)

    // Shadows: the card's faint lift (Card, 0 2 4 #16161605) and the floating composer's (0 8 28 10%).
    public static let cardShadow = fixed(hex: 0x161616, alpha: 0.02)
    public static let floatShadow = fixed(hex: 0x000000, alpha: 0.10)

    // Grok Bot layout neutrals. Opaque grays, so a selected row on the sidebar never doubles its fill.
    /// Sidebar, settings navigation and the iPhone home. Black like the canvas on dark, set apart by the divider.
    public static let bgSidebar = dynamic(lightHex: 0xF6F6F6, darkHex: 0x000000)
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

    // Dropdown menus (MorphDropdown)
    /// The menu card: white on light, a step above the composer on dark so it reads as floating.
    public static let menuSurface = dynamic(lightHex: 0xFFFFFF, darkHex: 0x161616)
    /// The row under the pointer or the arrow keys.
    public static let menuHighlight = dynamic(lightHex: 0xEFEFEF, darkHex: 0x262626)
    /// The menu card's outline.
    public static let menuStroke = dynamic(lightHex: 0xA4A4A4, lightAlpha: 0.22, darkHex: 0xFAFAFA, darkAlpha: 0.08)

    // The only hues in Morph: elevated permission modes in the composer, cautions, and Morph Code thread triage dots.
    /// Full access (warm amber).
    public static let accessFull = dynamic(lightHex: 0xD97706, darkHex: 0xF59E0B)
    /// Plan (quiet indigo).
    public static let accessPlan = dynamic(lightHex: 0x4F46E5, darkHex: 0x8B93F8)
    /// A caution, such as a nearly full context window, a running check, or a thread awaiting user action.
    public static var caution: Color { accessFull }
    /// Completed unread Morph Code turn (crisp green).
    public static let statusDone = dynamic(lightHex: 0x16A34A, darkHex: 0x22C55E)
    /// Failed Morph Code turn requiring attention (crisp red).
    public static let statusError = dynamic(lightHex: 0xDC2626, darkHex: 0xEF4444)

    /// Semantic dot color for a Morph Code thread's triage state (`nil` for running and calm idle threads).
    public static func codeStatus(_ status: CodeThreadVisualStatus) -> Color? {
        switch status {
        case .awaitingAction: return caution
        case .failed: return statusError
        case .completedUnread: return statusDone
        case .running, .idle: return nil
        }
    }
}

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
        case .headline: return 3
        case .subhead: return 3
        case .body: return 4.5
        case .callout: return 4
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
    /// Conversation and document reading size: 15pt on both macOS and iOS so headings (`subhead` 17pt,
    /// `headline` 20pt) keep a clear visual hierarchy above body prose on iPhone as well as Mac.
    static var reading: AnymorphTypeScale {
        .body
    }
}


// MARK: - 6. ButtonV2 (button/v2.tsx & v2.css.ts)

public enum AnymorphButtonSize {
    case lg      // 40pt, r10, body 14pt medium — page header actions
    case md      // 32pt, r8, footnote 12pt medium — panels, filters, cards
    case inline  // 24pt, r6, footnote 12pt regular — row micro-actions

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
    @Namespace private var tabNamespace

    public init(
        items: [Item],
        selection: Binding<Item>,
        title: @escaping (Item) -> String,
        count: @escaping (Item) -> Int? = { _ in nil }
    ) {
        self.items = items
        self._selection = selection
        self.title = title
        self.count = count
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
                                if let c = count(item), c > 0 {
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
        let fontSize: CGFloat = size <= 20 ? 9 : (size <= 28 ? 11 : 13)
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

/// Subtle shimmering status text ("Working", "Thinking · ...", live tool step):
/// a calm horizontal light sweep across muted monochrome ink, driven by Core Animation with zero per-frame
/// SwiftUI layout ticks.
public struct MorphShimmerText: View {
    public let text: String
    public let scale: AnymorphTypeScale
    public let weight: AnymorphFontWeight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isSweeping = false

    public init(_ text: String, scale: AnymorphTypeScale = .body, weight: AnymorphFontWeight = .base) {
        self.text = text
        self.scale = scale
        self.weight = weight
    }

    public var body: some View {
        let baseText = Text(text)
            .anymorphText(scale, weight: weight, color: AnymorphColor.fgTertiary)
            .lineLimit(1)
        if reduceMotion {
            baseText
        } else {
            baseText
                .overlay {
                    GeometryReader { proxy in
                        let width = max(proxy.size.width, 40)
                        let bandWidth = max(width * 0.56, 36)
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: AnymorphColor.fgPrimary, location: 0.5),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: bandWidth, height: max(proxy.size.height, 1))
                        .offset(x: isSweeping ? width + bandWidth * 0.25 : -bandWidth * 1.25)
                        .animation(
                            .linear(duration: 1.8).repeatForever(autoreverses: false),
                            value: isSweeping
                        )
                    }
                    .mask(
                        Text(text)
                            .anymorphText(scale, weight: weight, color: .white)
                            .lineLimit(1)
                    )
                    .allowsHitTesting(false)
                }
                .onAppear {
                    if !isSweeping {
                        isSweeping = true
                    }
                }
                .onDisappear {
                    isSweeping = false
                }
        }
    }
}

/// Quiet monochrome rotating sync icon for remote thread and workspace syncing.
/// Uses native SF Symbol rotation so idle layout stays at 0% CPU and respects Reduce Motion.
public struct MorphSyncIcon: View {
    public let size: CGFloat
    public let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(size: CGFloat = 12, color: Color = AnymorphColor.fgSecondary) {
        self.size = size
        self.color = color
    }

    public var body: some View {
        Image(systemName: "arrow.triangle.2.circlepath")
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(color)
            .symbolEffect(.rotate.byLayer, options: .repeat(.continuous), isActive: !reduceMotion)
    }
}

/// 2×2 animated dot matrix shown on running sidebar threads and active tool groups.
/// Uses native Core Animation `CALayer` keyframe animations on the GPU render server so active spinners incur
/// 0% main-thread SwiftUI layout/constraint churn.
public struct MorphRunningDots: View, Equatable {
    public let dotSize: CGFloat
    public let spacing: CGFloat
    public let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
        MorphRunningDotsLayerRepresentable(
            dotSize: dotSize,
            spacing: spacing,
            color: color,
            reduceMotion: reduceMotion
        )
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

#if os(macOS)
private struct MorphRunningDotsLayerRepresentable: NSViewRepresentable {
    let dotSize: CGFloat
    let spacing: CGFloat
    let color: Color
    let reduceMotion: Bool

    func makeNSView(context: Context) -> MorphRunningDotsNSView {
        MorphRunningDotsNSView(dotSize: dotSize, spacing: spacing, nsColor: NSColor(color), reduceMotion: reduceMotion)
    }

    func updateNSView(_ nsView: MorphRunningDotsNSView, context: Context) {
        nsView.configure(dotSize: dotSize, spacing: spacing, nsColor: NSColor(color), reduceMotion: reduceMotion)
    }
}

private final class MorphRunningDotsNSView: NSView {
    private let dotLayers: [CALayer] = (0..<4).map { _ in CALayer() }
    private var dotSize: CGFloat
    private var spacing: CGFloat
    private var nsColor: NSColor
    private var reduceMotion: Bool
    private var isAnimating = false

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

    init(dotSize: CGFloat, spacing: CGFloat, nsColor: NSColor, reduceMotion: Bool) {
        self.dotSize = dotSize
        self.spacing = spacing
        self.nsColor = nsColor
        self.reduceMotion = reduceMotion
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

    func configure(dotSize: CGFloat, spacing: CGFloat, nsColor: NSColor, reduceMotion: Bool) {
        let geometryChanged = self.dotSize != dotSize || self.spacing != spacing
        let colorChanged = self.nsColor != nsColor
        let motionChanged = self.reduceMotion != reduceMotion
        self.dotSize = dotSize
        self.spacing = spacing
        self.nsColor = nsColor
        self.reduceMotion = reduceMotion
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
        let shouldAnimate = window != nil && !reduceMotion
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

/// Exact Lucide-geometry vector icons for action bar iconography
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
}

public struct MorphLucideIcon: View {
    public let kind: MorphLucideKind
    public let size: CGFloat
    public let lineWidth: CGFloat

    public init(_ kind: MorphLucideKind, size: CGFloat = 13.5, lineWidth: CGFloat = 1.65) {
        self.kind = kind
        self.size = size
        self.lineWidth = lineWidth
    }

    public var body: some View {
        MorphLucideShape(kind: kind)
            .stroke(style: StrokeStyle(lineWidth: lineWidth * (size / 24.0) * (24.0 / 15.0), lineCap: .round, lineJoin: .round))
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
                .background(RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous).fill(AnymorphColor.bgSelected))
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
        appearance == .filled && !focused ? AnymorphColor.bgSubtle : AnymorphColor.bgBase
    }

    private var border: Color {
        switch appearance {
        case .outlined: return focused ? AnymorphColor.strokeStrong : AnymorphColor.strokeBase
        case .filled: return focused ? AnymorphColor.strokeBase : .clear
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
/// bot as a bare figure. Black in light mode and white in dark mode; the shapes pulse while the assistant works.
public struct MorphAssistantMark: View {
    /// The figure's width. The height follows its proportions (`MorphAssistantFigure.aspectRatio`).
    public let width: CGFloat
    public var isWorking: Bool

    public init(width: CGFloat = 20, isWorking: Bool = false) {
        self.width = width
        self.isWorking = isWorking
    }

    public var body: some View {
        if isWorking {
            MorphThinkingMark(width: width, color: AnymorphColor.fgPrimary)
        } else {
            Canvas { ctx, size in
                for path in MorphAssistantFigure.paths(in: size) {
                    ctx.fill(path, with: .color(AnymorphColor.fgPrimary), style: FillStyle(eoFill: true))
                }
            }
            .frame(width: width, height: width * MorphAssistantFigure.aspectRatio)
            // The assistant's name always sits next to the figure, so VoiceOver reads the name alone.
            .accessibilityHidden(true)
        }
    }
}

/// The assistant's figure with its three shapes pulsing in turn. Used while the assistant works.
public struct MorphThinkingMark: View {
    public var width: CGFloat
    public var color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsing = false

    public init(width: CGFloat = 16, color: Color = AnymorphColor.fgTertiary) {
        self.width = width
        self.color = color
    }

    public var body: some View {
        ZStack {
            ForEach(0..<3, id: \.self) { index in
                MorphAssistantFigurePiece(index: index)
                    .fill(color, style: FillStyle(eoFill: true))
                    .opacity(reduceMotion ? (index == 1 ? 0.95 : 0.55) : (isPulsing ? 1.0 : 0.25))
                    .animation(
                        reduceMotion
                            ? nil
                            : .easeInOut(duration: 0.55)
                                .repeatForever(autoreverses: true)
                                .delay(Double(index) * 0.22),
                        value: isPulsing
                    )
            }
        }
        .frame(width: width, height: width * MorphAssistantFigure.aspectRatio)
        .onAppear {
            if !reduceMotion && !isPulsing {
                isPulsing = true
            }
        }
        .onDisappear {
            isPulsing = false
        }
        .accessibilityLabel(L("Working.."))
    }
}

private struct MorphAssistantFigurePiece: Shape {
    let index: Int

    func path(in rect: CGRect) -> Path {
        let paths = MorphAssistantFigure.paths(in: rect.size)
        guard paths.indices.contains(index) else { return Path() }
        return paths[index]
    }
}

/// The chat header's identity: the assistant's figure alone, without its name beside it. The figure pulses while the
/// assistant works; `note` appears only when something needs attention, such as being offline. VoiceOver reads
/// `name`.
public struct MorphAssistantTitle: View {
    public let name: String
    public var note: String?
    public var isWorking: Bool
    public var scale: AnymorphTypeScale
    public var markWidth: CGFloat

    public init(
        name: String,
        note: String? = nil,
        isWorking: Bool = false,
        scale: AnymorphTypeScale = .callout,
        markWidth: CGFloat = 24
    ) {
        self.name = name
        self.note = note
        self.isWorking = isWorking
        self.scale = scale
        self.markWidth = markWidth
    }

    public var body: some View {
        HStack(spacing: 8) {
            MorphAssistantMark(width: markWidth, isWorking: isWorking)
            if let note {
                Text(note)
                    .anymorphText(scale, weight: .base, color: AnymorphColor.fgTertiary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([name, isWorking ? L("Working..") : nil, note].compactMap { $0 }.joined(separator: ", "))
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
        !isBusy && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
        .background(fieldShape.fill(AnymorphColor.bgGrouped))
        .overlay(fieldShape.strokeBorder(isFocused ? AnymorphColor.strokeBase : AnymorphColor.strokeLight, lineWidth: 1))
        .animation(AnymorphMotion.fast, value: isFocused)
        #else
        HStack(alignment: .bottom, spacing: 8) {
            accessory
            HStack(alignment: .bottom, spacing: 4) {
                field
                sendButton
            }
            .padding(4)
            .background(fieldShape.fill(AnymorphColor.bgGrouped))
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
                .background(Circle().fill(canSend ? AnymorphColor.bgInverse : AnymorphColor.bgSelected))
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
    /// Older activity keeps the names tools had before: list_inbox_threads, list_recent_gmail, list_slack_channels.
    public static func label(for tool: String) -> String {
        switch baseName(tool) {
        case "list_inbox", "list_inbox_threads", "staff_list_inbox": return L("Check inbox")
        case "staff_list_communications", "triage_scan": return L("Triage Slack · Email · Teams")
        case "staff_read_communication": return L("Read full message")
        case "read_conversation", "staff_read_conversation": return L("Read conversation")
        case "search_messages", "staff_search_messages": return L("Search messages")
        case "sync_channels", "staff_sync_channels": return L("Fetch new messages")
        case "mark_thread", "staff_mark_thread": return L("Update thread status")
        case "list_approvals", "staff_list_approvals": return L("Check pending approvals")
        case "search_space", "staff_search_space", "staff_list_space_docs": return L("Search Team Brain")
        case "staff_read_space_doc": return L("Read Team Brain template")
        case "staff_draft_email": return L("Draft new email")
        case "playbook_list", "playbook_load": return L("Run playbook")
        case "list_tasks", "staff_list_tasks": return L("Check tasks")
        case "save_memory_bubble", "staff_save_memory": return L("Save memory")
        case "staff_list_memories": return L("Check memories")
        case "staff_delete_memory": return L("Delete memory")
        case "create_task", "staff_create_task": return L("Add task")
        case "staff_complete_task": return L("Complete task")
        case "draft_customer_reply", "staff_draft_reply": return L("Draft reply")
        case "schedule_wakeup", "schedule_create": return L("Schedule routine")
        case "schedule_list": return L("Check routines")
        case "schedule_delete": return L("Stop routine")
        case "scheduled_wake": return L("Scheduled check")
        case "morphcode_pool_turn", "morphcode_staff_turn": return L("Staff task")
        case "search_gmail", "list_recent_gmail": return L("Check email")
        case "gmail_search": return L("Search email")
        case "gmail_read_thread": return L("Read email")
        case "list_calendar_events", "calendar_list_events": return L("Check calendar")
        case "list_slack_channels", "slack_list_conversations": return "Slack"
        case "slack_read_conversation": return L("Read Slack thread")
        case let name where name.hasPrefix("linear_"): return "Linear"
        case let name where name.hasPrefix("github_"): return "GitHub"
        case let name where name.hasPrefix("browser_"): return L("Browser")
        default: return L("Action")
        }
    }

    public static func icon(for tool: String) -> String {
        switch baseName(tool) {
        case "list_inbox", "list_inbox_threads", "staff_list_inbox", "read_conversation", "staff_read_conversation", "draft_customer_reply", "staff_draft_reply": return "bubble.left"
        case "search_messages", "staff_search_messages": return "magnifyingglass"
        case "sync_channels", "staff_sync_channels": return "arrow.triangle.2.circlepath"
        case "mark_thread", "staff_mark_thread", "staff_complete_task": return "checkmark.circle"
        case "list_approvals", "staff_list_approvals": return "checkmark.seal"
        case "search_space", "staff_search_space": return "doc.text.magnifyingglass"
        case "list_tasks", "staff_list_tasks", "create_task", "staff_create_task": return "checklist"
        case "save_memory_bubble", "staff_save_memory", "staff_list_memories", "staff_delete_memory": return "bookmark"
        case "schedule_wakeup", "scheduled_wake", "schedule_create", "schedule_list", "schedule_delete": return "clock"
        case "morphcode_pool_turn", "morphcode_staff_turn": return "sparkles"
        case "search_gmail", "list_recent_gmail", "gmail_search", "gmail_read_thread": return "envelope"
        case "list_calendar_events", "calendar_list_events": return "calendar"
        case "list_slack_channels", "slack_list_conversations", "slack_read_conversation": return "number"
        case let name where name.hasPrefix("browser_"): return "globe"
        default: return "circle"
        }
    }

    /// The service a tool reaches, shown by its logo in place of the symbol; nil for Morph's own tools.
    public static func brand(for tool: String) -> MorphBrand? {
        switch baseName(tool) {
        case "search_gmail", "list_recent_gmail", "gmail_search", "gmail_read_thread": return .gmail
        case "list_calendar_events", "calendar_list_events": return .googleCalendar
        case "list_slack_channels", "slack_list_conversations", "slack_read_conversation": return .slack
        case let name where name.hasPrefix("linear_"): return .linear
        case let name where name.hasPrefix("github_"): return .github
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

/// Lightweight Markdown renderer for assistant replies and Space documents.
/// Handles headings, bullet and numbered lists, quotes, fenced code, rules, tables, inline images and inline styles.
public struct MorphMarkdownText: View, Equatable {
    public let markdown: String
    public var scale: AnymorphTypeScale
    public var skipDuplicateTitle: String?
    public var preserveLineBreaks: Bool
    public var cacheParse: Bool
    public var defaultColor: Color
    public var imageLoader: ((String) async -> Data?)?
    public var onTapImage: ((String, Data) -> Void)?
    /// Draws runs of prose (paragraphs, headings, lists, quotes, rules) as one AppKit text view each on the Mac so a
    /// drag selects across paragraphs and list items. Code blocks, tables and images stay SwiftUI and end a selection.
    public var selectableText: Bool
    private let hasImageLoader: Bool
    private let hasOnTapImage: Bool
    /// Opens `path:line` references in Morph's reader when the conversation provides it.
    @Environment(\.morphOpenFileLocation) private var openFileLocation
    /// Offers Ask in Side Chat on selected text when the conversation provides it.
    @Environment(\.morphAskInSideChat) private var askInSideChat
    #if os(macOS)
    /// Sizes the selectable text on the same pixel grid SwiftUI sizes `Text` on.
    @Environment(\.displayScale) private var displayScale
    #endif

    public nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.markdown == rhs.markdown
            && lhs.scale == rhs.scale
            && lhs.skipDuplicateTitle == rhs.skipDuplicateTitle
            && lhs.preserveLineBreaks == rhs.preserveLineBreaks
            && lhs.cacheParse == rhs.cacheParse
            && lhs.defaultColor == rhs.defaultColor
            && lhs.selectableText == rhs.selectableText
            && lhs.hasImageLoader == rhs.hasImageLoader
            && lhs.hasOnTapImage == rhs.hasOnTapImage
    }

    public init(
        _ markdown: String,
        scale: AnymorphTypeScale = .reading,
        skipDuplicateTitle: String? = nil,
        preserveLineBreaks: Bool = false,
        cacheParse: Bool = true,
        defaultColor: Color = AnymorphColor.fgReading,
        imageLoader: ((String) async -> Data?)? = nil,
        onTapImage: ((String, Data) -> Void)? = nil,
        selectableText: Bool = false
    ) {
        self.markdown = markdown
        self.scale = scale
        self.skipDuplicateTitle = skipDuplicateTitle
        self.preserveLineBreaks = preserveLineBreaks
        self.cacheParse = cacheParse
        self.defaultColor = defaultColor
        self.imageLoader = imageLoader
        self.onTapImage = onTapImage
        self.selectableText = selectableText
        self.hasImageLoader = imageLoader != nil
        self.hasOnTapImage = onTapImage != nil
    }

    struct InlineImage: Hashable, Sendable {
        let alt: String
        let source: String
    }

    /// A lone image gets more height than one of several, which share a line while they fit.
    private static let singleImageMaxHeight: CGFloat = 360
    private static let groupedImageMaxHeight: CGFloat = 280

    enum Block: Identifiable, Hashable, Sendable {
        case heading(id: Int, level: Int, text: String)
        case bullet(id: Int, depth: Int, text: String)
        case task(id: Int, depth: Int, checked: Bool, text: String)
        case numbered(id: Int, depth: Int, marker: String, text: String)
        case quote(id: Int, text: String)
        case code(id: Int, language: String?, text: String)
        /// Images that follow one another. They share a line while they fit.
        case images(id: Int, items: [InlineImage])
        case rule(id: Int)
        case table(id: Int, headers: [String], rows: [[String]])
        case paragraph(id: Int, text: String)

        var id: Int {
            switch self {
            case .heading(let id, _, _), .bullet(let id, _, _), .task(let id, _, _, _), .numbered(let id, _, _, _), .quote(let id, _),
                 .code(let id, _, _), .images(let id, _), .rule(let id), .table(let id, _, _), .paragraph(let id, _):
                return id
            }
        }

        var layoutKind: MorphMarkdownLayout.BlockKind {
            switch self {
            case .heading(_, let level, _):
                return .heading(level)
            case .paragraph(_, let text):
                return .paragraph(isStandaloneEmphasis: MorphMarkdownLayout.isStandaloneEmphasisParagraph(text))
            case .bullet(_, let depth, _):
                return .bullet(depth: depth)
            case .task(_, let depth, _, _):
                return .task(depth: depth)
            case .numbered(_, let depth, _, _):
                return .numbered(depth: depth)
            case .quote:
                return .quote
            case .code:
                return .code
            case .images:
                return .images
            case .rule:
                return .rule
            case .table:
                return .table
            }
        }
    }

    nonisolated static func numberedMarker(_ line: String) -> (marker: String, rest: String)? {
        MorphMarkdownLayout.parseNumberedMarker(line)
    }

    private nonisolated static let imgSrcRegex = try? NSRegularExpression(pattern: #"src\s*=\s*["']([^"']+)["']"#, options: [.caseInsensitive])
    private nonisolated static let imgAltRegex = try? NSRegularExpression(pattern: #"alt\s*=\s*["']([^"']*)["']"#, options: [.caseInsensitive])
    private nonisolated static let embeddedImageRegex = try? NSRegularExpression(pattern: #"!\[([^\]]*)\]\(([^)\s]+(?:\s+"[^"]*")?)\)"#)

    private struct ParseCacheKey: Hashable, Sendable {
        let markdown: String
        let skipDuplicateTitle: String?
        let preserveLineBreaks: Bool
    }

    private struct InlineCacheKey: Hashable, Sendable {
        let raw: String
        let linkFiles: Bool
        let scale: AnymorphTypeScale
    }

    private struct InlineSegment: Sendable {
        let slice: AttributedString
        let pill: MorphInlineCodePillAttribute?
    }

    private struct RenderedInline: Sendable {
        let segments: [InlineSegment]
        let hasPills: Bool
    }

    private final class RenderCache: @unchecked Sendable {
        static let shared = RenderCache()
        private struct Entry<Value> {
            let value: Value
            var lastUsed: UInt64
        }
        private let lock = NSLock()
        private var blocksByKey: [ParseCacheKey: Entry<[Block]>] = [:]
        private var inlineByKey: [InlineCacheKey: Entry<RenderedInline>] = [:]
        private var tick: UInt64 = 0
        private let maxBlockEntries = 1024
        private let maxInlineEntries = 4096

        private func nextTickLocked() -> UInt64 {
            tick &+= 1
            return tick
        }

        private func evictOldestQuarterLocked<K: Hashable, V>(from dict: inout [K: Entry<V>], limit: Int) {
            guard dict.count >= limit else { return }
            let removeCount = max(1, limit / 4)
            let oldest = dict.sorted { $0.value.lastUsed < $1.value.lastUsed }.prefix(removeCount)
            for (k, _) in oldest {
                dict.removeValue(forKey: k)
            }
        }

        func blocks(for markdown: String, skipDuplicateTitle: String?, preserveLineBreaks: Bool, cache: Bool = true) -> [Block] {
            if !cache {
                return MorphMarkdownText.parse(markdown, skipDuplicateTitle: skipDuplicateTitle, preserveLineBreaks: preserveLineBreaks)
            }
            let key = ParseCacheKey(markdown: markdown, skipDuplicateTitle: skipDuplicateTitle, preserveLineBreaks: preserveLineBreaks)
            lock.lock()
            if var hit = blocksByKey[key] {
                hit.lastUsed = nextTickLocked()
                blocksByKey[key] = hit
                lock.unlock()
                return hit.value
            }
            lock.unlock()

            let parsed = MorphMarkdownText.parse(markdown, skipDuplicateTitle: skipDuplicateTitle, preserveLineBreaks: preserveLineBreaks)
            lock.lock()
            if let existing = blocksByKey[key] {
                lock.unlock()
                return existing.value
            }
            evictOldestQuarterLocked(from: &blocksByKey, limit: maxBlockEntries)
            blocksByKey[key] = Entry(value: parsed, lastUsed: nextTickLocked())
            lock.unlock()
            return parsed
        }

        func inlineRendered(_ raw: String, linkFiles: Bool, scale: AnymorphTypeScale, cache: Bool = true) -> RenderedInline? {
            let key = InlineCacheKey(raw: raw, linkFiles: linkFiles, scale: scale)
            if cache {
                lock.lock()
                if var hit = inlineByKey[key] {
                    hit.lastUsed = nextTickLocked()
                    inlineByKey[key] = hit
                    lock.unlock()
                    return hit.value
                }
                lock.unlock()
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
                        let boldFont = Font.system(size: scale.size, weight: .bold)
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
                rendered = RenderedInline(segments: segments, hasPills: true)
            }

            if cache {
                lock.lock()
                if inlineByKey[key] == nil {
                    evictOldestQuarterLocked(from: &inlineByKey, limit: maxInlineEntries)
                    inlineByKey[key] = Entry(value: rendered, lastUsed: nextTickLocked())
                }
                lock.unlock()
            }
            return rendered
        }
    }

    nonisolated static func standaloneImage(_ trimmed: String) -> (alt: String, source: String)? {
        if trimmed.hasPrefix("!["), trimmed.hasSuffix(")"),
           let mid = trimmed.range(of: "](") {
            let alt = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<mid.lowerBound])
            let rawSrc = String(trimmed[mid.upperBound..<trimmed.index(before: trimmed.endIndex)])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let cleaned = stripImageTitle(rawSrc)
            if !cleaned.isEmpty {
                return (alt, cleaned)
            }
        }
        if trimmed.lowercased().hasPrefix("<img "), trimmed.hasSuffix(">") {
            let ns = trimmed as NSString
            if let regex = imgSrcRegex,
               let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
               match.numberOfRanges > 1 {
                let src = ns.substring(with: match.range(at: 1))
                var alt = ""
                if let altRegex = imgAltRegex,
                   let altMatch = altRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
                   altMatch.numberOfRanges > 1 {
                    alt = ns.substring(with: altMatch.range(at: 1))
                }
                return (alt, src)
            }
        }
        return nil
    }

    private nonisolated static func stripImageTitle(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("<"), s.hasSuffix(">"), s.count >= 2 {
            s = String(s.dropFirst().dropLast())
        }
        if let space = s.firstIndex(of: " "),
           (s[space...].contains("\"") || s[space...].contains("'")) {
            s = String(s[..<space])
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func splitEmbeddedImages(_ text: String) -> [(isImage: Bool, alt: String, value: String)] {
        guard text.contains("![") else { return [(false, "", text)] }
        guard let regex = embeddedImageRegex else {
            return [(false, "", text)]
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return [(false, "", text)] }
        var segments: [(Bool, String, String)] = []
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                let prefix = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !prefix.isEmpty {
                    segments.append((false, "", prefix))
                }
            }
            let alt = ns.substring(with: m.range(at: 1))
            let src = stripImageTitle(ns.substring(with: m.range(at: 2)))
            if !src.isEmpty {
                segments.append((true, alt, src))
            }
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            let tail = ns.substring(from: cursor).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                segments.append((false, "", tail))
            }
        }
        return segments
    }

    private nonisolated static func normalizeListItemText(_ text: String) -> String {
        if let heading = MorphMarkdownLayout.parseHeading(text) {
            return "**\(heading.text)**"
        }
        return text
    }

    nonisolated static func startsBlock(_ trimmed: String) -> Bool {
        MorphMarkdownLayout.parseHeading(trimmed) != nil
            || MorphMarkdownLayout.isHorizontalRule(trimmed)
            || MorphMarkdownLayout.parseTaskMarker(trimmed) != nil
            || MorphMarkdownLayout.parseBulletMarker(trimmed) != nil
            || trimmed.hasPrefix(">") || trimmed.hasPrefix("|")
            || trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~")
            || standaloneImage(trimmed) != nil
            || MorphMarkdownLayout.parseNumberedMarker(trimmed) != nil
    }

    nonisolated static func parse(_ markdown: String, skipDuplicateTitle: String?, preserveLineBreaks: Bool) -> [Block] {
        let lines = markdown.components(separatedBy: .newlines)
        var result: [Block] = []
        var i = 0
        var nextId = 0
        var listIndentStack: [Int] = []
        var previousWasBlank = false

        func push(_ make: (Int) -> Block) {
            result.append(make(nextId))
            nextId += 1
        }
        func pushImage(alt: String, source: String) {
            let image = InlineImage(alt: alt, source: source)
            if case .images(let id, let items)? = result.last {
                result[result.count - 1] = .images(id: id, items: items + [image])
            } else {
                push { .images(id: $0, items: [image]) }
            }
        }

        while i < lines.count {
            let rawLine = lines[i]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                previousWasBlank = true
                i += 1
                continue
            }
            let indentCols = MorphMarkdownLayout.leadingIndentColumns(rawLine)

            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                listIndentStack.removeAll()
                let fenceChar: Character = trimmed.hasPrefix("~~~") ? "~" : "`"
                let fenceLen = max(3, trimmed.prefix(while: { $0 == fenceChar }).count)
                let closingFence = String(repeating: fenceChar, count: fenceLen)
                let rawLang = String(trimmed.dropFirst(fenceLen)).trimmingCharacters(in: .whitespaces)
                let language = rawLang.isEmpty ? nil : rawLang
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(closingFence) {
                    code.append(lines[i])
                    i += 1
                }
                i += 1
                let text = code.joined(separator: "\n")
                push { .code(id: $0, language: language, text: text) }
            } else if let img = standaloneImage(trimmed) {
                listIndentStack.removeAll()
                pushImage(alt: img.alt, source: img.source)
                i += 1
            } else if MorphMarkdownLayout.isHorizontalRule(trimmed) {
                listIndentStack.removeAll()
                push { .rule(id: $0) }
                i += 1
            } else if let heading = MorphMarkdownLayout.parseHeading(trimmed) {
                listIndentStack.removeAll()
                i += 1
                if heading.level == 1, result.isEmpty,
                   let dup = skipDuplicateTitle?.trimmingCharacters(in: .whitespaces),
                   heading.text.caseInsensitiveCompare(dup) == .orderedSame {
                    previousWasBlank = false
                    continue
                }
                push { .heading(id: $0, level: heading.level, text: heading.text) }
            } else if trimmed.hasPrefix("|"), i + 1 < lines.count,
                      MorphMarkdownLayout.isTableSeparatorRow(lines[i + 1].trimmingCharacters(in: .whitespaces)) {
                listIndentStack.removeAll()
                let headers = MorphMarkdownLayout.splitTableRow(trimmed)
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let row = lines[i].trimmingCharacters(in: .whitespaces)
                    guard row.hasPrefix("|") else { break }
                    rows.append(MorphMarkdownLayout.splitTableRow(row))
                    i += 1
                }
                push { .table(id: $0, headers: headers, rows: rows) }
            } else if let task = MorphMarkdownLayout.parseTaskMarker(trimmed) {
                let depth = MorphMarkdownLayout.resolveListDepth(columns: indentCols, indentStack: &listIndentStack)
                push { .task(id: $0, depth: depth, checked: task.checked, text: normalizeListItemText(task.rest)) }
                i += 1
            } else if let bulletText = MorphMarkdownLayout.parseBulletMarker(trimmed) {
                let depth = MorphMarkdownLayout.resolveListDepth(columns: indentCols, indentStack: &listIndentStack)
                push { .bullet(id: $0, depth: depth, text: normalizeListItemText(bulletText)) }
                i += 1
            } else if let numbered = MorphMarkdownLayout.parseNumberedMarker(trimmed) {
                let depth = MorphMarkdownLayout.resolveListDepth(columns: indentCols, indentStack: &listIndentStack)
                push { .numbered(id: $0, depth: depth, marker: numbered.marker, text: normalizeListItemText(numbered.rest)) }
                i += 1
            } else if trimmed.hasPrefix(">") {
                listIndentStack.removeAll()
                var quoteLines: [String] = []
                while i < lines.count {
                    let qTrimmed = lines[i].trimmingCharacters(in: .whitespaces)
                    if qTrimmed.hasPrefix(">") {
                        var inner = String(qTrimmed.dropFirst())
                        if inner.hasPrefix(" ") || inner.hasPrefix("\t") {
                            inner.removeFirst()
                        }
                        quoteLines.append(inner)
                        i += 1
                    } else {
                        break
                    }
                }
                let text = quoteLines.joined(separator: "\n")
                push { .quote(id: $0, text: text) }
            } else if !previousWasBlank, indentCols >= 2, let last = result.last, last.layoutKind.isList {
                let joiner = preserveLineBreaks ? "\n" : " "
                switch last {
                case .bullet(let id, let depth, let existing):
                    result[result.count - 1] = .bullet(id: id, depth: depth, text: existing + joiner + trimmed)
                case .task(let id, let depth, let checked, let existing):
                    result[result.count - 1] = .task(id: id, depth: depth, checked: checked, text: existing + joiner + trimmed)
                case .numbered(let id, let depth, let marker, let existing):
                    result[result.count - 1] = .numbered(id: id, depth: depth, marker: marker, text: existing + joiner + trimmed)
                default:
                    break
                }
                i += 1
            } else {
                listIndentStack.removeAll()
                var paragraph = [trimmed]
                i += 1
                while i < lines.count {
                    let next = lines[i].trimmingCharacters(in: .whitespaces)
                    if next.isEmpty || startsBlock(next) { break }
                    paragraph.append(next)
                    i += 1
                }
                let text = paragraph.joined(separator: preserveLineBreaks ? "\n" : " ")
                for seg in splitEmbeddedImages(text) {
                    if seg.isImage {
                        pushImage(alt: seg.alt, source: seg.value)
                    } else {
                        push { .paragraph(id: $0, text: seg.value) }
                    }
                }
            }
            previousWasBlank = false
        }
        return result
    }

    nonisolated static func containsInlineMarkdownSyntax(_ raw: String) -> Bool {
        for byte in raw.utf8 {
            switch byte {
            case 96, 42, 95, 126, 91, 60, 92: // ` * _ ~ [ < \
                return true
            default:
                continue
            }
        }
        return false
    }

    /// Prewarms block parsing, inline `AttributedString`s, and syntax-highlighted code blocks off `@MainActor`
    /// so switching to a cached or freshly loaded thread hits warm caches with zero synchronous parsing stalls.
    public nonisolated static func prewarm(
        markdown: String,
        scale: AnymorphTypeScale = .reading,
        skipDuplicateTitle: String? = nil,
        preserveLineBreaks: Bool = false,
        linkFiles: Bool = true
    ) {
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let blocks = RenderCache.shared.blocks(
            for: markdown,
            skipDuplicateTitle: skipDuplicateTitle,
            preserveLineBreaks: preserveLineBreaks,
            cache: true
        )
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
            case .code(_, let language, let text):
                let detected = MorphSyntaxHighlighter.detectLanguage(hint: language, filePath: nil)
                _ = SyntaxHighlightCache.shared.renderedBlock(text, language: detected)
            case .table(_, let headers, let rows):
                for cell in headers where containsInlineMarkdownSyntax(cell) {
                    _ = RenderCache.shared.inlineRendered(cell, linkFiles: linkFiles, scale: .footnote, cache: true)
                }
                for row in rows {
                    for cell in row where containsInlineMarkdownSyntax(cell) {
                        _ = RenderCache.shared.inlineRendered(cell, linkFiles: linkFiles, scale: .footnote, cache: true)
                    }
                }
            case .images, .rule:
                break
            }
        }
    }

    /// Prewarms the visible tail of a thread's assistant messages (Markdown + syntax highlighting) off `@MainActor`.
    public nonisolated static func prewarm(messages: [CodeMessage], tailLimit: Int = 24, linkFiles: Bool = true) {
        let tail = messages.suffix(tailLimit)
        for message in tail {
            guard message.role == "assistant" else { continue }
            guard !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            prewarm(markdown: message.content, scale: .reading, preserveLineBreaks: false, linkFiles: linkFiles)
        }
    }

    @ViewBuilder
    private func inlineText(
        _ raw: String,
        scale targetScale: AnymorphTypeScale? = nil,
        weight: AnymorphFontWeight = .base,
        color: Color = AnymorphColor.fgReading
    ) -> some View {
        let resolvedScale = targetScale ?? scale
        if !Self.containsInlineMarkdownSyntax(raw) {
            Text(raw)
                .anymorphText(resolvedScale, weight: weight, color: color)
        } else if let rendered = RenderCache.shared.inlineRendered(
            raw,
            linkFiles: openFileLocation != nil,
            scale: resolvedScale,
            cache: cacheParse
        ) {
            let combined: Text = rendered.segments.reduce(Text("")) { partial, seg in
                let piece = seg.pill.map { Text(seg.slice).customAttribute($0) } ?? Text(seg.slice)
                return partial + piece
            }
            if rendered.hasPills {
                combined
                    .anymorphText(resolvedScale, weight: weight, color: color)
                    .background {
                        combined
                            .anymorphText(resolvedScale, weight: weight, color: color)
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
                combined
                    .anymorphText(resolvedScale, weight: weight, color: color)
            }
        } else {
            Text(raw)
                .anymorphText(resolvedScale, weight: weight, color: color)
        }
    }

    static func cellHasImage(_ text: String) -> Bool {
        text.contains("![") && splitEmbeddedImages(text).contains(where: \.isImage)
    }

    /// A table cell: its words, and any pictures in it as pictures.
    @ViewBuilder
    private func tableCell(_ text: String, isHeader: Bool) -> some View {
        let weight: AnymorphFontWeight = isHeader ? .strong : .base
        let color = isHeader ? AnymorphColor.fgPrimary : AnymorphColor.fgReading
        if Self.cellHasImage(text) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(Self.splitEmbeddedImages(text).enumerated()), id: \.offset) { _, segment in
                    if segment.isImage {
                        MorphInlineImageView(
                            source: segment.value,
                            alt: segment.alt,
                            maxHeight: Self.groupedImageMaxHeight,
                            loader: imageLoader,
                            onTap: onTapImage
                        )
                    } else {
                        inlineText(segment.value, scale: .footnote, weight: weight, color: color)
                    }
                }
            }
        } else {
            inlineText(text, scale: .footnote, weight: weight, color: color)
        }
    }

    /// Sends file links to Morph's reader and falls back to the system handler for web links without
    /// subscribing every Markdown block to `@Environment(\.openURL)`.
    fileprivate static func makeFileAwareOpenURL(_ openFile: MorphOpenFileLocationAction) -> OpenURLAction {
        OpenURLAction { url in
            MainActor.assumeIsolated {
                if let location = MorphFileLink.location(from: url) {
                    openFile(path: location.path, line: location.line)
                    return .handled
                }
                return .systemAction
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

    public var body: some View {
        let blocks = RenderCache.shared.blocks(
            for: markdown,
            skipDuplicateTitle: skipDuplicateTitle,
            preserveLineBreaks: preserveLineBreaks,
            cache: cacheParse
        )
        VStack(alignment: .leading, spacing: 0) {
            #if os(macOS)
            if selectableText && MorphSelectableMarkdown.isEnabled {
                selectableBlocks(blocks)
            } else {
                separateBlocks(blocks)
            }
            #else
            separateBlocks(blocks)
            #endif
        }
        .tint(AnymorphColor.fgLink)
        .textSelection(.enabled)
        .modifier(MorphFileAwareOpenURLModifier(openFileLocation: openFileLocation))
    }

    /// Every block as its own SwiftUI view, so a selection never leaves the block it starts in.
    @ViewBuilder
    private func separateBlocks(_ blocks: [Block]) -> some View {
        ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
            let prevKind = index > 0 ? blocks[index - 1].layoutKind : nil
            let topGap = CGFloat(MorphMarkdownLayout.topSpacing(previous: prevKind, current: block.layoutKind))
            blockView(block)
                .padding(.top, topGap)
        }
    }

    #if os(macOS)
    /// Runs of prose as one selectable AppKit text view each; code blocks, tables and images between them as before.
    @ViewBuilder
    private func selectableBlocks(_ blocks: [Block]) -> some View {
        let segments = Self.selectableSegments(blocks, preserveLineBreaks: preserveLineBreaks)
        let linkFiles = openFileLocation != nil
        ForEach(segments) { segment in
            Group {
                switch segment.content {
                case .text(let textBlocks):
                    MorphSelectableMarkdownTextView(
                        content: MorphSelectableMarkdownContent.make(
                            blocks: textBlocks,
                            scale: scale,
                            defaultColor: defaultColor,
                            preserveLineBreaks: preserveLineBreaks,
                            linkFiles: linkFiles,
                            displayScale: displayScale,
                            cache: cacheParse
                        ),
                        openFileLocation: openFileLocation,
                        askInSideChat: askInSideChat
                    )
                case .block(let block):
                    blockView(block)
                }
            }
            .padding(.top, segment.topGap)
        }
    }
    #endif

    @ViewBuilder
    private func blockView(_ block: Block) -> some View {
        switch block {
        case .heading(_, let level, let text):
            let color = level >= 6 ? AnymorphColor.fgSecondary : AnymorphColor.fgPrimary
            inlineText(text, scale: headingScale(for: level), weight: .strong, color: color)
                .fixedSize(horizontal: false, vertical: true)
        case .bullet(_, let depth, let text):
            let marker = depth == 0 ? "•" : (depth == 1 ? "◦" : "–")
            let markerColor = depth == 0 ? AnymorphColor.fgSecondary : AnymorphColor.fgTertiary
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker)
                    .anymorphText(scale, color: markerColor)
                    .frame(minWidth: 10, alignment: .center)
                inlineText(text, color: defaultColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(4 + min(depth, 4) * 18))
        case .task(_, let depth, let checked, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(checked ? AnymorphColor.fgPrimary : AnymorphColor.fgSecondary)
                inlineText(text, color: checked ? AnymorphColor.fgSecondary : defaultColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(4 + min(depth, 4) * 18))
        case .numbered(_, let depth, let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(marker)
                    .anymorphText(scale, color: AnymorphColor.fgSecondary, tabular: true)
                    .frame(minWidth: 18, alignment: .trailing)
                inlineText(text, color: defaultColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(2 + min(depth, 4) * 18))
        case .quote(_, let text):
            MorphMarkdownText(
                text,
                scale: scale,
                preserveLineBreaks: preserveLineBreaks,
                cacheParse: cacheParse,
                defaultColor: AnymorphColor.fgSecondary,
                imageLoader: imageLoader,
                onTapImage: onTapImage,
                selectableText: selectableText
            )
            .equatable()
            .padding(.leading, 12)
            .overlay(alignment: .leading) {
                Rectangle().fill(AnymorphColor.strokeBase).frame(width: 2)
            }
        case .code(_, let language, let text):
            MorphMarkdownCodeBlock(language: language, text: text, cacheHighlight: cacheParse)
        case .images(_, let items):
            MorphFlowLayout(spacing: 8, lineSpacing: 10) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    MorphInlineImageView(
                        source: item.source,
                        alt: item.alt,
                        maxHeight: items.count > 1 ? Self.groupedImageMaxHeight : Self.singleImageMaxHeight,
                        loader: imageLoader,
                        onTap: onTapImage
                    )
                }
            }
        case .rule:
            AnymorphDivider().padding(.vertical, 2)
        case .paragraph(_, let text):
            let isLead = MorphMarkdownLayout.isStandaloneEmphasisParagraph(text)
            inlineText(text, color: isLead ? AnymorphColor.fgPrimary : defaultColor)
                .fixedSize(horizontal: false, vertical: true)
        case .table(_, let headers, let rows):
            MorphMarkdownTableView(
                headers: headers,
                rows: rows,
                hasImages: (headers + rows.joined()).contains(where: Self.cellHasImage),
                cell: { text, isHeader in
                    tableCell(text, isHeader: isHeader)
                }
            )
        }
    }
}

private struct MorphFileAwareOpenURLModifier: ViewModifier {
    let openFileLocation: MorphOpenFileLocationAction?

    func body(content: Content) -> some View {
        if let openFileLocation {
            content.environment(\.openURL, MorphMarkdownText.makeFileAwareOpenURL(openFileLocation))
        } else {
            content
        }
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
private struct MorphMarkdownTableView<Cell: View>: View {
    let headers: [String]
    let rows: [[String]]
    /// Whether a cell holds a picture, which turns the rows into cards where columns would squeeze it.
    let hasImages: Bool
    @ViewBuilder let cell: (_ text: String, _ isHeader: Bool) -> Cell
    @State private var layoutMode: MorphMarkdownTableLayoutMode

    init(
        headers: [String],
        rows: [[String]],
        hasImages: Bool,
        @ViewBuilder cell: @escaping (_ text: String, _ isHeader: Bool) -> Cell
    ) {
        self.headers = headers
        self.rows = rows
        self.hasImages = hasImages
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
                ScrollView(.horizontal, showsIndicators: true) {
                    tableGrid
                        .frame(width: minTotalWidth)
                        .fixedSize(horizontal: false, vertical: true)
                }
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
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(0..<columnCount, id: \.self) { col in
                        let text = col < row.count ? row[col] : ""
                        let header = col < headers.count ? headers[col] : ""
                        if col == 0, !text.isEmpty, !MorphMarkdownText.cellHasImage(text) {
                            cell(text, true)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if !text.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                if !header.isEmpty {
                                    Text(header)
                                        .anymorphText(.caption, weight: .strong, color: AnymorphColor.fgSecondary)
                                }
                                cell(text, false)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var tableGrid: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(0..<columnCount, id: \.self) { col in
                    let text = col < headers.count ? headers[col] : ""
                    cell(text, true)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }
            }
            .background(AnymorphColor.bgSubtle)

            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                AnymorphDivider()
                    .gridCellUnsizedAxes(.horizontal)
                GridRow {
                    ForEach(0..<columnCount, id: \.self) { col in
                        let text = col < row.count ? row[col] : ""
                        cell(text, false)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                    }
                }
            }
        }
    }
}

/// File references in answers: `src/foo.ts:42` in inline code and links such as `[file.go:42](/abs/file.go:42)`.
enum MorphFileLink {
    static let scheme = "morph-file"

    private static let referencePattern = try? NSRegularExpression(
        pattern: #"^((?:~|\.{1,2})?/?(?:[\w@.+-]+/)*[\w@+-][\w@.+-]*\.[A-Za-z][A-Za-z0-9]{0,9})(?::(\d+)(?::\d+)?)?$"#
    )
    private static let lineSuffixPattern = try? NSRegularExpression(pattern: #"^(.+?)(?::(\d+)(?::\d+)?|#L(\d+)(?:-L?\d+)?)$"#)
    private static let webSchemes: Set<String> = ["http", "https", "mailto", "tel", "sms", "ftp", "data"]

    static func url(path: String, line: Int?) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "open"
        var items = [URLQueryItem(name: "path", value: path)]
        if let line {
            items.append(URLQueryItem(name: "line", value: String(line)))
        }
        components.queryItems = items
        return components.url
    }

    /// The path and line an inline code span names. Plain names such as `node.js` are left alone: a reference
    /// needs a folder or a line number.
    static func reference(_ raw: String) -> (path: String, line: Int?)? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let range = NSRange(text.startIndex..., in: text)
        guard let match = referencePattern?.firstMatch(in: text, range: range),
              let pathRange = Range(match.range(at: 1), in: text) else { return nil }
        let path = String(text[pathRange])
        let line = Range(match.range(at: 2), in: text).flatMap { Int(text[$0]) }
        guard path.contains("/") || line != nil else { return nil }
        return (path, line)
    }

    /// The file a link opens, or nil for a web link.
    static func location(from url: URL) -> (path: String, line: Int?)? {
        let scheme = url.scheme?.lowercased()
        if scheme == Self.scheme {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard let path = items.first(where: { $0.name == "path" })?.value, !path.isEmpty else { return nil }
            return (path, items.first(where: { $0.name == "line" })?.value.flatMap(Int.init))
        }
        if scheme == "file" {
            // A file URL keeps "#L42" (or non-line fragments like "#page=5") outside the path.
            return MorphFileViewerSupport.parseFileURL(url)
        }
        let raw = url.absoluteString.removingPercentEncoding ?? url.absoluteString
        if let scheme {
            // `[foo.ts:42](foo.ts:42)` parses "foo.ts" as a scheme.
            guard !webSchemes.contains(scheme), let reference = reference(raw) else { return nil }
            return reference
        }
        guard !raw.isEmpty, !raw.hasPrefix("#"), !raw.hasPrefix("?") else { return nil }
        return splitLine(raw)
    }

    /// "/a/b.go:42", "/a/b.go:42:7" and "/a/b.go#L42" → the path and 42.
    private static func splitLine(_ raw: String) -> (path: String, line: Int?)? {
        guard !raw.isEmpty else { return nil }
        let range = NSRange(raw.startIndex..., in: raw)
        guard let match = lineSuffixPattern?.firstMatch(in: raw, range: range),
              let pathRange = Range(match.range(at: 1), in: raw) else { return (raw, nil) }
        let lineRange = Range(match.range(at: 2), in: raw) ?? Range(match.range(at: 3), in: raw)
        return (String(raw[pathRange]), lineRange.flatMap { Int(raw[$0]) })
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

    var body: some View {
        if !lazy && !wraps && highlightedLine == nil && !tintsDiffLines,
           let precomputedAttributed, !lines.isEmpty {
            HStack(alignment: .top, spacing: 12) {
                if showsLineNumbers {
                    Text((1...lines.count).map(String.init).joined(separator: "\n"))
                        .font(.system(size: fontSize, design: .monospaced))
                        .foregroundStyle(AnymorphColor.fgQuaternary)
                        .multilineTextAlignment(.trailing)
                        .frame(width: gutterWidth, alignment: .trailing)
                        .fixedSize(horizontal: true, vertical: true)
                        .accessibilityHidden(true)
                }
                Text(precomputedAttributed)
                    .fixedSize(horizontal: true, vertical: true)
                    .frame(alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 1)
            .frame(minWidth: minRowWidth, alignment: .leading)
        } else if lazy {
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
            let tokens = lines[index]
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                if showsLineNumbers {
                    Text(String(index + 1))
                        .font(.system(size: fontSize - 1, design: .monospaced))
                        .foregroundStyle(AnymorphColor.fgQuaternary)
                        .frame(width: gutterWidth, alignment: .trailing)
                        .accessibilityHidden(true)
                }
                Text(tokens.isEmpty ? AttributedString(" ") : MorphSyntaxPalette.attributedLine(tokens, fontSize: fontSize))
                    .fixedSize(horizontal: !wraps, vertical: true)
                    .frame(maxWidth: wraps ? .infinity : nil, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 1)
            .frame(minWidth: minRowWidth, alignment: .leading)
            .background(rowBackground(index: index, tokens: tokens))
            .id(index + 1)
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

    private struct Key: Hashable {
        let language: String
        let codeHash: Int
        let codeCount: Int
        let exactCode: String?

        init(language: String, code: String) {
            self.language = language
            self.codeCount = code.utf8.count
            self.codeHash = code.hashValue
            // Keep exact string for blocks up to 32 KB to guarantee zero collisions; hash+length for huge blocks.
            self.exactCode = self.codeCount <= 32_768 ? code : nil
        }
    }

    private struct Entry {
        let lines: [[SyntaxToken]]
        var attributedBySize: [Int: AttributedString] = [:]
        var lastUsed: UInt64
    }

    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]
    private var tick: UInt64 = 0
    private let maxEntries = 512

    private static func buildAttributed(_ lines: [[SyntaxToken]], fontSize: CGFloat) -> AttributedString {
        var out = AttributedString()
        for (idx, lineTokens) in lines.enumerated() {
            if idx > 0 {
                out.append(AttributedString("\n"))
            }
            if lineTokens.isEmpty {
                var blank = AttributedString(" ")
                blank.font = .system(size: fontSize, design: .monospaced)
                out.append(blank)
            } else {
                out.append(MorphSyntaxPalette.attributedLine(lineTokens, fontSize: fontSize))
            }
        }
        return out
    }

    func tokenize(_ code: String, language: String) -> [[SyntaxToken]] {
        let key = Key(language: language, code: code)
        lock.lock()
        tick &+= 1
        if var hit = entries[key] {
            hit.lastUsed = tick
            entries[key] = hit
            lock.unlock()
            return hit.lines
        }
        lock.unlock()

        let lines = MorphSyntaxHighlighter.tokenize(code, language: language)
        lock.lock()
        if let existing = entries[key] {
            lock.unlock()
            return existing.lines
        }
        evictIfNeededLocked()
        tick &+= 1
        entries[key] = Entry(lines: lines, lastUsed: tick)
        lock.unlock()
        return lines
    }

    func renderedBlock(_ code: String, language: String, fontSize: CGFloat = 12) -> (lines: [[SyntaxToken]], attributed: AttributedString) {
        let key = Key(language: language, code: code)
        let sizeKey = Int((fontSize * 10).rounded())
        var cachedLines: [[SyntaxToken]]?
        lock.lock()
        tick &+= 1
        if var hit = entries[key] {
            hit.lastUsed = tick
            if let attr = hit.attributedBySize[sizeKey] {
                entries[key] = hit
                lock.unlock()
                return (hit.lines, attr)
            }
            entries[key] = hit
            cachedLines = hit.lines
        }
        lock.unlock()

        let lines = cachedLines ?? MorphSyntaxHighlighter.tokenize(code, language: language)
        let attr = Self.buildAttributed(lines, fontSize: fontSize)
        lock.lock()
        tick &+= 1
        if var hit = entries[key] {
            hit.lastUsed = tick
            hit.attributedBySize[sizeKey] = attr
            entries[key] = hit
            lock.unlock()
            return (hit.lines, attr)
        }
        evictIfNeededLocked()
        entries[key] = Entry(lines: lines, attributedBySize: [sizeKey: attr], lastUsed: tick)
        lock.unlock()
        return (lines, attr)
    }

    private func evictIfNeededLocked() {
        guard entries.count >= maxEntries else { return }
        let removeCount = max(1, maxEntries / 4)
        let oldest = entries.sorted { $0.value.lastUsed < $1.value.lastUsed }.prefix(removeCount)
        for (k, _) in oldest {
            entries.removeValue(forKey: k)
        }
    }
}

/// Codex-style fenced code block: language label, syntax colors, line numbers from three lines on, a wrap toggle
/// and one-click clipboard copy.
private struct MorphMarkdownCodeBlock: View {
    let language: String?
    let text: String
    var cacheHighlight: Bool = true
    @State private var copied = false
    @State private var wraps = false

    var body: some View {
        let detectedLanguage = MorphSyntaxHighlighter.detectLanguage(hint: language, filePath: nil)
        let cachedBlock: (lines: [[SyntaxToken]], attributed: AttributedString)? = (cacheHighlight && !wraps)
            ? SyntaxHighlightCache.shared.renderedBlock(text, language: detectedLanguage)
            : nil
        let lines: [[SyntaxToken]] = cachedBlock?.lines
            ?? (cacheHighlight
                ? SyntaxHighlightCache.shared.tokenize(text, language: detectedLanguage)
                : MorphSyntaxHighlighter.tokenize(text, language: detectedLanguage))
        let numbered = lines.count >= 3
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
                            .anymorphText(.caption, weight: wraps ? .emphasis : .base, color: wraps ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                    }
                    .foregroundStyle(wraps ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .accessibilityAddTraits(wraps ? .isSelected : [])
                .help(wraps ? L("Disable word wrap") : L("Wrap long lines"))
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
            .background(AnymorphColor.bgGrouped)

            AnymorphDivider()

            Group {
                if wraps {
                    MorphCodeLines(lines: lines, showsLineNumbers: numbered, wraps: true)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        MorphCodeLines(
                            lines: lines,
                            showsLineNumbers: numbered,
                            precomputedAttributed: cachedBlock?.attributed
                        )
                    }
                }
            }
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .background(AnymorphColor.bgSubtle)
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

/// Inline image card for Markdown replies, tool-generated charts/screenshots, and attachments.
/// Supports local disk paths, `data:image/...;base64,...`, public URLs, and authenticated workspace loaders.
/// The card is exactly as big as the picture: it keeps the picture's proportions, never grows past its own size, the
/// space it is given or `maxHeight`, and leaves no empty margin beside it.
public struct MorphInlineImageView: View {
    public let source: String
    public var alt: String
    public var maxHeight: CGFloat
    public var maxWidth: CGFloat
    public var preloadedData: Data?
    public var loader: ((String) async -> Data?)?
    public var onTap: ((String, Data) -> Void)?

    @State private var loadedSource: String?
    @State private var loadedData: Data?
    @State private var decodedImage: (image: Image, size: CGSize)?
    @State private var isLoading = false
    @State private var failed = false
    @State private var retryCount = 0

    public init(
        source: String,
        alt: String = "",
        maxHeight: CGFloat = 360,
        maxWidth: CGFloat = .infinity,
        preloadedData: Data? = nil,
        loader: ((String) async -> Data?)? = nil,
        onTap: ((String, Data) -> Void)? = nil
    ) {
        self.source = source
        self.alt = alt
        self.maxHeight = maxHeight
        self.maxWidth = maxWidth
        self.preloadedData = preloadedData
        self.loader = loader
        self.onTap = onTap
    }

    private var imageShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
    }

    public var body: some View {
        let effectiveData = preloadedData ?? loadedData
        VStack(alignment: .leading, spacing: 6) {
            if let data = effectiveData, Self.isSVG(data: data, source: source),
               let svgMarkup = String(data: data, encoding: .utf8) {
                let width = min(Self.svgPreferredWidth(svgMarkup, maxHeight: maxHeight), maxWidth)
                let height = min(Self.svgPreferredHeight(svgMarkup, maxWidth: width, maxHeight: maxHeight), maxHeight)
                MorphInlineSVGView(svg: svgMarkup)
                    .frame(maxWidth: width)
                    .frame(height: height)
                    .background(AnymorphColor.bgBase)
                    .clipShape(imageShape)
                    .overlay(imageShape.strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
                if !alt.isEmpty {
                    Text(alt)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(2)
                        .frame(maxWidth: width, alignment: .leading)
                }
            } else if let data = effectiveData, let decoded = decodedImage ?? Self.cachedOrDecode(data, maxHeight: maxHeight) {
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
                        onTap?(alt.isEmpty ? Self.displayName(source) : alt, data)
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
        .task(id: "\(source)#\(retryCount)") {
            if loadedSource != source {
                loadedSource = source
                loadedData = nil
                decodedImage = nil
                failed = false
            }
            if let preloadedData {
                if !Self.isSVG(data: preloadedData, source: source), decodedImage == nil {
                    let maxH = maxHeight
                    let decoded = await Task.detached(priority: .userInitiated) {
                        Self.cachedOrDecode(preloadedData, maxHeight: maxH)
                    }.value
                    guard !Task.isCancelled else { return }
                    decodedImage = decoded
                }
                return
            }
            if loadedData != nil { return }
            isLoading = true
            failed = false
            defer { isLoading = false }
            let data = await Self.resolveData(source: source, loader: loader)
            guard !Task.isCancelled else { return }
            guard let data else {
                failed = true
                return
            }
            if Self.isSVG(data: data, source: source) {
                loadedData = data
                return
            }
            let maxH = maxHeight
            let decoded = await Task.detached(priority: .userInitiated) {
                Self.cachedOrDecode(data, maxHeight: maxH)
            }.value
            guard !Task.isCancelled else { return }
            if let decoded {
                loadedData = data
                decodedImage = decoded
            } else {
                failed = true
            }
        }
    }

    static func isSVG(data: Data, source: String) -> Bool {
        let lowerSource = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowerSource.hasPrefix("data:image/svg+xml") { return true }
        let withoutQuery = lowerSource.split(separator: "?").first.map(String.init) ?? lowerSource
        if withoutQuery.hasSuffix(".svg") { return true }
        let prefix = String(decoding: data.prefix(512), as: UTF8.self).lowercased()
        return prefix.contains("<svg")
    }

    private static func svgViewBoxSize(_ svg: String) -> CGSize? {
        let pattern = #"viewBox\s*=\s*["']\s*[-\d.]+\s+[-\d.]+\s+([\d.]+)\s+([\d.]+)\s*["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: svg, range: NSRange(svg.startIndex..., in: svg)),
              match.numberOfRanges >= 3,
              let wRange = Range(match.range(at: 1), in: svg),
              let hRange = Range(match.range(at: 2), in: svg),
              let w = Double(svg[wRange]), let h = Double(svg[hRange]), w > 0, h > 0 else {
            return nil
        }
        return CGSize(width: w, height: h)
    }

    private static func svgPreferredWidth(_ svg: String, maxHeight: CGFloat) -> CGFloat {
        if let vb = svgViewBoxSize(svg) {
            return max(120, min(600, fittedWidth(of: vb, maxHeight: maxHeight)))
        }
        return 420
    }

    private static func svgPreferredHeight(_ svg: String, maxWidth: CGFloat, maxHeight: CGFloat) -> CGFloat {
        if let vb = svgViewBoxSize(svg) {
            let effectiveWidth = maxWidth.isFinite ? maxWidth : 420
            let aspectH = effectiveWidth * (vb.height / vb.width)
            return max(80, min(maxHeight, aspectH))
        }
        return min(240, maxHeight)
    }

    /// The width a picture of `size` takes at the tallest allowed: never past its own size, never past `maxHeight`.
    static func fittedWidth(of size: CGSize, maxHeight: CGFloat) -> CGFloat {
        guard size.width > 0, size.height > 0 else { return 0 }
        return min(size.height, maxHeight) * size.width / size.height
    }

    /// Bounded memory cache for downsampled inline images so SwiftUI body passes never re-decode raw bytes
    /// and huge 4K screenshots stay within a tight ImageIO memory budget.
    private final class DecodedImageEntry: NSObject, @unchecked Sendable {
        let image: Image
        let size: CGSize
        init(image: Image, size: CGSize) {
            self.image = image
            self.size = size
        }
    }

    nonisolated(unsafe) private static let decodedCache: NSCache<NSString, DecodedImageEntry> = {
        let cache = NSCache<NSString, DecodedImageEntry>()
        cache.countLimit = 48
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    /// Decodes (and downsamples to display pixel size when large) with bounded caching.
    nonisolated static func cachedOrDecode(_ data: Data, maxHeight: CGFloat) -> (image: Image, size: CGSize)? {
        let maxPixelSize = max(512, min(1600, Int(ceil(maxHeight * 2.5))))
        let digest = SHA256.hash(data: data)
        let key = "\(digest.prefix(16).map { String(format: "%02x", $0) }.joined()):\(maxPixelSize)" as NSString
        if let hit = decodedCache.object(forKey: key) {
            return (hit.image, hit.size)
        }
        let decoded: (image: Image, size: CGSize)?
        let pixelCost: Int
        if let source = CGImageSourceCreateWithData(data as CFData, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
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
        decodedCache.setObject(DecodedImageEntry(image: decoded.image, size: decoded.size), forKey: key, cost: max(1, pixelCost))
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

    private static func resolveData(source: String, loader: ((String) async -> Data?)?) async -> Data? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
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
        if let loader, let data = await loader(trimmed) {
            return data
        }
        if let url = URL(string: trimmed), url.scheme == "http" || url.scheme == "https" {
            if let (data, resp) = try? await URLSession.shared.data(from: url),
               let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                return data
            }
        }
        return nil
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
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        loadIfNeeded(webView, coordinator: context.coordinator)
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        loadIfNeeded(nsView, coordinator: context.coordinator)
    }

    private func loadIfNeeded(_ webView: WKWebView, coordinator: Coordinator) {
        let key = "\(isDark ? "d" : "l"):\(svg.hashValue):\(svg.utf8.count)"
        guard coordinator.lastKey != key else { return }
        coordinator.lastKey = key
        webView.loadHTMLString(Self.wrapHTML(svg: svg, isDark: isDark), baseURL: nil)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastKey: String?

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
        let key = "\(isDark ? "d" : "l"):\(svg.hashValue):\(svg.utf8.count)"
        guard coordinator.lastKey != key else { return }
        coordinator.lastKey = key
        webView.loadHTMLString(Self.wrapHTML(svg: svg, isDark: isDark), baseURL: nil)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastKey: String?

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

public struct MorphLightboxImageItem: Identifiable, Equatable {
    public let id = UUID()
    public let title: String
    public let data: Data

    public init(title: String, data: Data) {
        self.title = title
        self.data = data
    }
}

/// Syntax-tinted unified diff card shared by inline turn blocks and the Git inspector.
public struct MorphDiffBlockView: View {
    public let title: String
    public let diffText: String
    public var defaultCollapsed: Bool
    @State private var collapsed: Bool
    @State private var copied = false

    public init(title: String = L("Changes (Diff)"), diffText: String, defaultCollapsed: Bool = false) {
        self.title = title
        self.diffText = diffText
        self.defaultCollapsed = defaultCollapsed
        _collapsed = State(initialValue: defaultCollapsed)
    }

    private var stats: (added: Int, removed: Int) {
        var add = 0
        var del = 0
        for line in diffText.components(separatedBy: .newlines) {
            if line.hasPrefix("+"), !line.hasPrefix("+++") { add += 1 }
            else if line.hasPrefix("-"), !line.hasPrefix("---") { del += 1 }
        }
        return (add, del)
    }

    public var body: some View {
        let s = stats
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
                        if s.added > 0 {
                            Text("+\(s.added)")
                                .anymorphText(.caption, weight: .emphasis, color: Color.green.opacity(0.85), monospaced: true)
                        }
                        if s.removed > 0 {
                            Text("-\(s.removed)")
                                .anymorphText(.caption, weight: .emphasis, color: Color.red.opacity(0.85), monospaced: true)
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
                    MorphLucideIcon(copied ? .check : .copy, size: 12.5)
                        .foregroundStyle(AnymorphColor.fgTertiary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.morphPlain)
                .help(L("Copy Patch"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(AnymorphColor.bgGrouped)

            if !collapsed {
                AnymorphDivider()
                ScrollView(.horizontal, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        let lines = diffText.components(separatedBy: .newlines).prefix(260)
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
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
        if line.hasPrefix("+"), !line.hasPrefix("+++") { return Color.green.opacity(0.9) }
        if line.hasPrefix("-"), !line.hasPrefix("---") { return Color.red.opacity(0.9) }
        if line.hasPrefix("@@") || line.hasPrefix("diff --git") { return AnymorphColor.accessPlan }
        return AnymorphColor.fgSecondary
    }

    private func diffBackground(_ line: String) -> Color {
        if line.hasPrefix("+"), !line.hasPrefix("+++") { return Color.green.opacity(0.08) }
        if line.hasPrefix("-"), !line.hasPrefix("---") { return Color.red.opacity(0.08) }
        if line.hasPrefix("@@") { return AnymorphColor.bgSubtle }
        return .clear
    }
}

/// Notice: a floating capsule at the top of the window. It fades on its own, an error later than info, or closes from
/// its button.
public struct MorphNoticeToast: View {
    public let text: String
    public let isError: Bool
    public let onClose: () -> Void

    public init(text: String, isError: Bool, onClose: @escaping () -> Void) {
        self.text = text
        self.isError = isError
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
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
            .accessibilityLabel(L("Close"))
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .background {
            Capsule()
                .fill(AnymorphColor.bgBase)
                .shadow(color: AnymorphColor.floatShadow, radius: 12, x: 0, y: 6)
        }
        .overlay(Capsule().strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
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
            .background(RoundedRectangle(cornerRadius: AnymorphRadius.xxl, style: .continuous).fill(AnymorphColor.bgGrouped))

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

/// Grok Bot's popup button: the current choice and a chevron on the selected gray. It opens its choices as
/// MorphMenuItem rows in a dropdown under it, lined up with its trailing edge. Settings rows and the scheduled task
/// editor put their choices in it.
public struct MorphPopupButton<Items: View>: View {
    public let title: String
    public let brand: MorphBrand?
    public let disabled: Bool
    private let menuWidth: CGFloat
    private let name: String?
    private let items: () -> Items

    /// - Parameter name: The menu's accessibility identifier, which the DEBUG screenshot harness also opens it by.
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
        MorphDropdown(placement: .belowTrailing, width: menuWidth, name: name, content: items) {
            HStack(spacing: 6) {
                if let brand {
                    MorphBrandMark(brand, size: 12, color: disabled ? AnymorphColor.fgDisabled : AnymorphColor.fgPrimary)
                }
                Text(title)
                    .anymorphText(.footnote, weight: .emphasis, color: disabled ? AnymorphColor.fgDisabled : AnymorphColor.fgPrimary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgTertiary)
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous).fill(AnymorphColor.bgSelected))
            .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
        }
        .fixedSize()
        .disabled(disabled)
    }
}

/// Logos of the AI engines and services Morph works with. They come from the asset catalog (`Brands`) as
/// one-color vector glyphs, so they take the ink of the text around them in both themes and never bring a
/// brand color into the monochrome screen.
public enum MorphBrand: String, CaseIterable, Sendable {
    case openai, claude, gemini, deepseek, google, gmail, googleCalendar, slack, kakaotalk, naverworks, jandi, teams
    case github, linear
    case onepassword, notion, figma, cloudflare, vercel, supabase, stripe, sentry, atlassian

    public var assetName: String { "brand-" + rawValue.lowercased() }

    /// The service's name, for a logo's tooltip and VoiceOver.
    public var displayName: String {
        switch self {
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
        case .onepassword: return "1Password"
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
        case "gemini": self = .gemini
        case "deepseek", "venice": self = .deepseek
        case "google": self = .google
        case "gmail": self = .gmail
        case "slack": self = .slack
        case "kakaotalk": self = .kakaotalk
        case "naverworks": self = .naverworks
        case "jandi": self = .jandi
        case "teams", "microsoft_teams", "msteams": self = .teams
        case "github": self = .github
        case "linear": self = .linear
        case "onepassword", "1password": self = .onepassword
        case "notion": self = .notion
        case "figma": self = .figma
        case "cloudflare": self = .cloudflare
        case "vercel": self = .vercel
        case "supabase": self = .supabase
        case "stripe": self = .stripe
        case "sentry": self = .sentry
        case "atlassian", "jira", "confluence": self = .atlassian
        default: return nil
        }
    }

    /// The logo behind a model id such as `gemini-4-neon-medium` or `claude-opus-5-5-high`.
    public init?(model: String) {
        let raw = model.lowercased()
        let id = raw.contains("/") ? String(raw.split(separator: "/", maxSplits: 1).last ?? Substring(raw)) : raw
        if id.hasPrefix("gemini") || raw.hasPrefix("gemini/") {
            self = .gemini
        } else if id.hasPrefix("claude") || raw.hasPrefix("claude/") {
            self = .claude
        } else if id.hasPrefix("gpt") || id.hasPrefix("codex") || raw.hasPrefix("codex/") {
            self = .openai
        } else if id.hasPrefix("deepseek") || id.hasPrefix("venice") || raw.hasPrefix("deepseek/") {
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
        Image(brand.assetName)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .foregroundStyle(color)
            .accessibilityHidden(true)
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
        case "onepassword", "1password": return MorphServiceIcon("key.fill")
        case "notion": return MorphServiceIcon("doc.text")
        case "anymorph": return MorphServiceIcon("sparkles")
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
        case "gemini": return "Gemini"
        case "deepseek": return "DeepSeek"
        case "venice": return "Venice"
        case "onepassword", "1password": return "1Password"
        case "google": return "Google"
        case "slack": return "Slack"
        case "github": return "GitHub"
        case "linear": return "Linear"
        case "notion": return "Notion"
        case "anymorph": return "Anymorph"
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
        case "naverworks": return "NAVER WORKS"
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
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(AnymorphColor.fgTertiary)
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
                            .font(.system(size: 9.5, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(AnymorphColor.fgTertiary)
                            .lineLimit(1)
                    }
                }
                .frame(minWidth: compact ? 48 : nil, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text(label)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgTertiary)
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

/// The assistant's bubble while it works: the assistant's figure pulsing in turn.
public struct MorphTypingBubble: View {
    public init() {}

    public var body: some View {
        MorphThinkingMark(width: 20, color: AnymorphColor.fgSecondary)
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

    public init(diameter: CGFloat = 28, appearance: MorphRoundButtonAppearance = .plain) {
        self.diameter = diameter
        self.appearance = appearance
    }

    public func makeBody(configuration: Configuration) -> some View {
        RoundButton(configuration: configuration, diameter: diameter, appearance: appearance)
    }

    private struct RoundButton: View {
        let configuration: Configuration
        let diameter: CGFloat
        let appearance: MorphRoundButtonAppearance
        @State private var hovered = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: (diameter * 0.44).rounded(), weight: .medium))
                .foregroundStyle(isEnabled ? AnymorphColor.fgPrimary : AnymorphColor.fgDisabled)
                .frame(width: diameter, height: diameter)
                .background { plate }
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
                Circle().fill(configuration.isPressed ? AnymorphColor.bgSelected : (hovered ? AnymorphColor.bgHover : Color.clear))
            case .floating:
                Circle()
                    .fill(configuration.isPressed ? AnymorphColor.bgSelected : (hovered ? AnymorphColor.bgHover : AnymorphColor.bgCard))
                    .overlay(Circle().strokeBorder(hovered ? AnymorphColor.strokeBase : AnymorphColor.strokeLight, lineWidth: 1))
                    .shadow(color: Color.black.opacity(0.08), radius: 8, x: 0, y: 2)
            case .outlined:
                Circle()
                    .fill(configuration.isPressed || hovered ? AnymorphColor.bgHover : AnymorphColor.bgCard)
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
                .contentShape(Capsule())
                .opacity(isEnabled && prominence == .primary && configuration.isPressed ? 0.85 : 1)
                .scaleEffect(isEnabled && configuration.isPressed ? 0.97 : 1)
                .animation(AnymorphMotion.instant, value: configuration.isPressed)
                .animation(AnymorphMotion.fast, value: hovered)
                .onHover { hovered = $0 }
                .morphPointerCursor()
        }

        private var background: Color {
            guard isEnabled else { return prominence == .plain ? .clear : AnymorphColor.bgDisabled }
            switch prominence {
            case .primary: return AnymorphColor.bgInverse
            // The selected gray reads on white cards and on gray blocks alike; hovering lightens it.
            case .secondary: return hovered || configuration.isPressed ? AnymorphColor.bgSelected.opacity(0.65) : AnymorphColor.bgSelected
            case .plain: return hovered || configuration.isPressed ? AnymorphColor.bgHover : .clear
            }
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
    }

    func morphRound(diameter: CGFloat = 28, _ appearance: MorphRoundButtonAppearance = .plain) -> some View {
        buttonStyle(MorphRoundButtonStyle(diameter: diameter, appearance: appearance))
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
            .font(.system(size: 10, weight: .semibold))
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

/// A Grok Bot sidebar row: a leading avatar or tile, the name with its time and a one-line preview underneath.
/// A status can end its line. The open row sits on the selected gray, a hovered one on the hover gray.
public struct MorphSidebarRow<Leading: View, Trailing: View>: View {
    public let title: String
    public let subtitle: String?
    public let meta: String?
    public let isSelected: Bool
    /// When provided, the parent view owns hover tracking and `MorphSidebarRow` skips registering a duplicate `.onHover`.
    public let externalHover: Bool?
    public let action: () -> Void
    private let leading: Leading
    private let trailing: Trailing
    @State private var hovered = false

    public init(
        _ title: String,
        subtitle: String? = nil,
        meta: String? = nil,
        isSelected: Bool = false,
        externalHover: Bool? = nil,
        action: @escaping () -> Void,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.meta = meta
        self.isSelected = isSelected
        self.externalHover = externalHover
        self.action = action
        self.leading = leading()
        self.trailing = trailing()
    }

    private var effectiveHovered: Bool {
        externalHover ?? hovered
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                leading
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(title)
                            .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let meta, !meta.isEmpty {
                            Text(meta)
                                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                                .lineLimit(1)
                        }
                        trailing
                    }
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                    .fill(isSelected ? AnymorphColor.bgSelected : (effectiveHovered ? AnymorphColor.bgHover : Color.clear))
            )
            .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
        }
        .buttonStyle(.morphPlain)
        .onHover { isInside in
            guard externalHover == nil else { return }
            if hovered != isInside {
                hovered = isInside
            }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

extension MorphSidebarRow where Trailing == EmptyView {
    /// A row with only its leading avatar or tile.
    public init(
        _ title: String,
        subtitle: String? = nil,
        meta: String? = nil,
        isSelected: Bool = false,
        externalHover: Bool? = nil,
        action: @escaping () -> Void,
        @ViewBuilder leading: () -> Leading
    ) {
        self.init(
            title,
            subtitle: subtitle,
            meta: meta,
            isSelected: isSelected,
            externalHover: externalHover,
            action: action,
            leading: leading,
            trailing: { EmptyView() }
        )
    }
}

