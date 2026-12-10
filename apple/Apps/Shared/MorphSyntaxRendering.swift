import SwiftUI
import MorphCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Muted, Anymorph-harmonious semantic syntax and diff palette for light and dark appearances.
/// Avoids neon/system-blue oversaturation while making code, diffs, and terminals effortless to scan.
public enum MorphSyntaxPalette {
    private static func dynamic(lightHex: UInt32, lightAlpha: CGFloat = 1.0, darkHex: UInt32, darkAlpha: CGFloat = 1.0) -> Color {
        #if os(macOS)
        let nsColor = NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? darkHex : lightHex
            let alpha = isDark ? darkAlpha : lightAlpha
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255.0,
                green: CGFloat((hex >> 8) & 0xFF) / 255.0,
                blue: CGFloat(hex & 0xFF) / 255.0,
                alpha: alpha
            )
        }
        return Color(nsColor: nsColor)
        #else
        let uiColor = UIColor { trait in
            let isDark = trait.userInterfaceStyle == .dark
            let hex = isDark ? darkHex : lightHex
            let alpha = isDark ? darkAlpha : lightAlpha
            return UIColor(
                red: CGFloat((hex >> 16) & 0xFF) / 255.0,
                green: CGFloat((hex >> 8) & 0xFF) / 255.0,
                blue: CGFloat(hex & 0xFF) / 255.0,
                alpha: alpha
            )
        }
        return Color(uiColor: uiColor)
        #endif
    }

    public static let keyword = dynamic(lightHex: 0x8F3F71, darkHex: 0xD3869B)
    public static let type = dynamic(lightHex: 0x2B6CB0, darkHex: 0x83A598)
    public static let string = dynamic(lightHex: 0x2F7A4D, darkHex: 0x98C379)
    public static let number = dynamic(lightHex: 0xB45309, darkHex: 0xE5C07B)
    public static let comment = dynamic(lightHex: 0x737373, darkHex: 0x8A8A8A)
    public static let property = dynamic(lightHex: 0x0F766E, darkHex: 0x7EC8C1)
    public static let function = dynamic(lightHex: 0x4F46E5, darkHex: 0x9FA8FA)
    public static let `operator` = dynamic(lightHex: 0x525252, darkHex: 0xB5B5B5)

    // Subtle diff foreground & line tint colors
    public static let diffAddFg = dynamic(lightHex: 0x166534, darkHex: 0x86EFAC)
    public static let diffAddBg = dynamic(lightHex: 0x16A34A, lightAlpha: 0.10, darkHex: 0x22C55E, darkAlpha: 0.14)
    public static let diffRemoveFg = dynamic(lightHex: 0x991B1B, darkHex: 0xFCA5A5)
    public static let diffRemoveBg = dynamic(lightHex: 0xDC2626, lightAlpha: 0.09, darkHex: 0xEF4444, darkAlpha: 0.14)
    public static let diffHeaderFg = dynamic(lightHex: 0x525252, darkHex: 0xA3A3A3)
    public static let diffHeaderBg = dynamic(lightHex: 0xA4A4A4, lightAlpha: 0.09, darkHex: 0xFAFAFA, darkAlpha: 0.06)

    public static func color(for kind: SyntaxTokenKind) -> Color {
        switch kind {
        case .plain: return AnymorphColor.fgPrimary
        case .keyword: return keyword
        case .type: return type
        case .string: return string
        case .number: return number
        case .comment: return comment
        case .property: return property
        case .function: return function
        case .operator: return `operator`
        case .diffAdd: return diffAddFg
        case .diffRemove: return diffRemoveFg
        case .diffHeader: return diffHeaderFg
        }
    }

    /// Builds a styled `AttributedString` for a single tokenized line of code.
    public static func attributedLine(_ tokens: [SyntaxToken], fontSize: CGFloat = 12) -> AttributedString {
        var result = AttributedString()
        let baseFont = Font.system(size: fontSize, design: .monospaced)
        for token in tokens {
            var part = AttributedString(token.text)
            part.font = token.kind == .keyword ? baseFont.weight(.medium) : baseFont
            part.foregroundColor = color(for: token.kind)
            result.append(part)
        }
        return result
    }

    /// Builds a multi-line syntax-highlighted `AttributedString` for compact inline code blocks.
    public static func attributedCode(_ code: String, language: String?, fontSize: CGFloat = 12) -> AttributedString {
        let lines = MorphSyntaxHighlighter.tokenize(code, language: language)
        var out = AttributedString()
        for (idx, lineTokens) in lines.enumerated() {
            if idx > 0 {
                out.append(AttributedString("\n"))
            }
            out.append(attributedLine(lineTokens, fontSize: fontSize))
        }
        return out
    }
}

/// Environment hook allowing Markdown links and tool rows to open `path:line` inside Morph's code reader.
/// Conforms to `Equatable` via a stable `identity` so SwiftUI skips invalidating every `MorphMarkdownText` in
/// kept-alive conversation panes when a closure wrapper is recreated with the same target project/worktree.
public struct MorphOpenFileLocationAction: Sendable, Equatable {
    public let identity: String
    public let handler: @MainActor @Sendable (_ path: String, _ line: Int?) -> Void

    public init(identity: String = "default", _ handler: @escaping @MainActor @Sendable (_ path: String, _ line: Int?) -> Void) {
        self.identity = identity
        self.handler = handler
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity
    }

    @MainActor
    public func callAsFunction(path: String, line: Int? = nil) {
        handler(path, line)
    }
}

extension EnvironmentValues {
    @Entry public var morphOpenFileLocation: MorphOpenFileLocationAction? = nil
    @Entry public var morphAskInSideChat: MorphAskInSideChatAction? = nil
}

/// Environment hook for Ask in Side Chat on text selected in an answer: opens the thread's side chat with the text
/// quoted in its composer. Equatable by `identity`, the thread, for the same reason as `MorphOpenFileLocationAction`.
public struct MorphAskInSideChatAction: Sendable, Equatable {
    public let identity: String
    public let handler: @MainActor @Sendable (_ text: String) -> Void

    public init(identity: String, _ handler: @escaping @MainActor @Sendable (_ text: String) -> Void) {
        self.identity = identity
        self.handler = handler
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity
    }

    @MainActor
    public func callAsFunction(_ text: String) {
        handler(text)
    }
}
