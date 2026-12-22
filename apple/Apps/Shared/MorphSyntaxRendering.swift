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
    #if os(macOS)
    typealias PlatformColor = NSColor
    private typealias PlatformFont = NSFont
    #else
    typealias PlatformColor = UIColor
    private typealias PlatformFont = UIFont
    #endif

    private static func dynamicPlatformColor(
        lightHex: UInt32,
        lightAlpha: CGFloat = 1.0,
        darkHex: UInt32,
        darkAlpha: CGFloat = 1.0
    ) -> PlatformColor {
        #if os(macOS)
        return NSColor(name: nil) { appearance in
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
        #else
        return UIColor { trait in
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
        #endif
    }

    private static func swiftUIColor(_ color: PlatformColor) -> Color {
        #if os(macOS)
        Color(nsColor: color)
        #else
        Color(uiColor: color)
        #endif
    }

    private static let plainPlatform = dynamicPlatformColor(lightHex: 0x161616, darkHex: 0xFAFAFA)
    private static let keywordPlatform = dynamicPlatformColor(lightHex: 0xAE0061, darkHex: 0xFFA8CF)
    private static let typePlatform = dynamicPlatformColor(lightHex: 0x1E5AAF, darkHex: 0x6FD4F2)
    private static let stringPlatform = dynamicPlatformColor(lightHex: 0x007C5A, darkHex: 0x00BC74)
    private static let numberPlatform = dynamicPlatformColor(lightHex: 0xAA6800, darkHex: 0xFAA12A)
    private static let commentPlatform = dynamicPlatformColor(lightHex: 0x737373, darkHex: 0x8A8A8A)
    private static let propertyPlatform = dynamicPlatformColor(lightHex: 0x007E76, darkHex: 0x00C0A6)
    private static let functionPlatform = dynamicPlatformColor(lightHex: 0x626DF5, darkHex: 0x9B8CFF)
    private static let operatorPlatform = dynamicPlatformColor(lightHex: 0x525252, darkHex: 0xB5B5B5)
    private static let diffAddFgPlatform = dynamicPlatformColor(lightHex: 0x007C5A, darkHex: 0x00BC74)
    private static let diffAddBgPlatform = dynamicPlatformColor(lightHex: 0x00BD75, lightAlpha: 0.10, darkHex: 0x00AD65, darkAlpha: 0.14)
    private static let diffRemoveFgPlatform = dynamicPlatformColor(lightHex: 0xB70034, darkHex: 0xFF616E)
    private static let diffRemoveBgPlatform = dynamicPlatformColor(lightHex: 0xF04C5A, lightAlpha: 0.09, darkHex: 0xFF435C, darkAlpha: 0.14)
    private static let diffHeaderFgPlatform = dynamicPlatformColor(lightHex: 0x525252, darkHex: 0xA3A3A3)
    private static let diffHeaderBgPlatform = dynamicPlatformColor(lightHex: 0xA4A4A4, lightAlpha: 0.09, darkHex: 0xFAFAFA, darkAlpha: 0.06)

    public static let keyword = swiftUIColor(keywordPlatform)
    public static let type = swiftUIColor(typePlatform)
    public static let string = swiftUIColor(stringPlatform)
    public static let number = swiftUIColor(numberPlatform)
    public static let comment = swiftUIColor(commentPlatform)
    public static let property = swiftUIColor(propertyPlatform)
    public static let function = swiftUIColor(functionPlatform)
    public static let `operator` = swiftUIColor(operatorPlatform)

    // Subtle diff foreground & line tint colors aligned with Anymorph success/danger families
    public static let diffAddFg = swiftUIColor(diffAddFgPlatform)
    public static let diffAddBg = swiftUIColor(diffAddBgPlatform)
    public static let diffRemoveFg = swiftUIColor(diffRemoveFgPlatform)
    public static let diffRemoveBg = swiftUIColor(diffRemoveBgPlatform)
    public static let diffHeaderFg = swiftUIColor(diffHeaderFgPlatform)
    public static let diffHeaderBg = swiftUIColor(diffHeaderBgPlatform)

    static func platformColor(for kind: SyntaxTokenKind) -> PlatformColor {
        switch kind {
        case .plain: return plainPlatform
        case .keyword: return keywordPlatform
        case .type: return typePlatform
        case .string: return stringPlatform
        case .number: return numberPlatform
        case .comment: return commentPlatform
        case .property: return propertyPlatform
        case .function: return functionPlatform
        case .operator: return operatorPlatform
        case .diffAdd: return diffAddFgPlatform
        case .diffRemove: return diffRemoveFgPlatform
        case .diffHeader: return diffHeaderFgPlatform
        }
    }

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

    private nonisolated(unsafe) static let plain12Attrs: [NSAttributedString.Key: Any] = [
        .font: PlatformFont.monospacedSystemFont(ofSize: 12, weight: .regular),
        .foregroundColor: plainPlatform,
    ]
    private nonisolated(unsafe) static let keyword12Attrs: [NSAttributedString.Key: Any] = [
        .font: PlatformFont.monospacedSystemFont(ofSize: 12, weight: .medium),
        .foregroundColor: keywordPlatform,
    ]

    private static func plainAttributes(fontSize: CGFloat) -> [NSAttributedString.Key: Any] {
        if fontSize == 12 {
            return plain12Attrs
        }
        return [
            .font: PlatformFont.monospacedSystemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: plainPlatform,
        ]
    }

    private static func keywordAttributes(fontSize: CGFloat) -> [NSAttributedString.Key: Any] {
        if fontSize == 12 {
            return keyword12Attrs
        }
        return [
            .font: PlatformFont.monospacedSystemFont(ofSize: fontSize, weight: .medium),
            .foregroundColor: keywordPlatform,
        ]
    }

    /// Builds a styled `AttributedString` for a single tokenized line of code via single-allocation
    /// `NSMutableAttributedString` bulk editing (avoiding per-token `AttributedString` CoW appends).
    public static func attributedLine(_ tokens: [SyntaxToken], fontSize: CGFloat = 12) -> AttributedString {
        guard !tokens.isEmpty else { return AttributedString() }
        var byteCount = 0
        for token in tokens {
            byteCount += token.text.utf8.count
        }
        var fullText = ""
        fullText.reserveCapacity(byteCount)
        for token in tokens {
            fullText.append(token.text)
        }
        let plainAttrs = plainAttributes(fontSize: fontSize)
        let mutable = NSMutableAttributedString(string: fullText, attributes: plainAttrs)
        if tokens.count == 1 && tokens[0].kind == .plain {
            return AttributedString(mutable)
        }
        let keywordAttrs = keywordAttributes(fontSize: fontSize)
        mutable.beginEditing()
        var offset = 0
        for token in tokens {
            let len = token.text.utf16.count
            if len > 0, token.kind != .plain {
                let range = NSRange(location: offset, length: len)
                if token.kind == .keyword {
                    mutable.addAttributes(keywordAttrs, range: range)
                } else {
                    mutable.addAttribute(.foregroundColor, value: platformColor(for: token.kind), range: range)
                }
            }
            offset += len
        }
        mutable.endEditing()
        return AttributedString(mutable)
    }

    /// Builds a multi-line syntax-highlighted `AttributedString` for a slice of tokenized lines using a single
    /// `NSMutableAttributedString` allocation and bulk `beginEditing()`/`endEditing()` range attribute passes.
    public static func attributedLines(
        _ lines: ArraySlice<[SyntaxToken]>,
        fontSize: CGFloat = 12,
        blankLineSpace: Bool = true
    ) -> AttributedString {
        guard !lines.isEmpty else { return AttributedString() }
        var estimatedBytes = lines.count
        for line in lines {
            if line.isEmpty {
                if blankLineSpace { estimatedBytes += 1 }
            } else {
                for token in line {
                    estimatedBytes += token.text.utf8.count
                }
            }
        }
        var fullText = ""
        fullText.reserveCapacity(estimatedBytes)
        var hasStyledTokens = false
        for (idx, lineTokens) in lines.enumerated() {
            if idx > 0 {
                fullText.append("\n")
            }
            if lineTokens.isEmpty {
                if blankLineSpace {
                    fullText.append(" ")
                }
            } else {
                for token in lineTokens {
                    fullText.append(token.text)
                    if token.kind != .plain {
                        hasStyledTokens = true
                    }
                }
            }
        }

        let plainAttrs = plainAttributes(fontSize: fontSize)
        let mutable = NSMutableAttributedString(string: fullText, attributes: plainAttrs)
        if !hasStyledTokens {
            return AttributedString(mutable)
        }

        let keywordAttrs = keywordAttributes(fontSize: fontSize)
        mutable.beginEditing()
        var offset = 0
        for (idx, lineTokens) in lines.enumerated() {
            if idx > 0 {
                offset += 1 // "\n"
            }
            if lineTokens.isEmpty {
                if blankLineSpace {
                    offset += 1 // " "
                }
                continue
            }
            for token in lineTokens {
                let len = token.text.utf16.count
                if len > 0, token.kind != .plain {
                    let range = NSRange(location: offset, length: len)
                    if token.kind == .keyword {
                        mutable.addAttributes(keywordAttrs, range: range)
                    } else {
                        mutable.addAttribute(.foregroundColor, value: platformColor(for: token.kind), range: range)
                    }
                }
                offset += len
            }
        }
        mutable.endEditing()
        return AttributedString(mutable)
    }

    public static func attributedLines(
        _ lines: [[SyntaxToken]],
        fontSize: CGFloat = 12,
        blankLineSpace: Bool = true
    ) -> AttributedString {
        attributedLines(lines[...], fontSize: fontSize, blankLineSpace: blankLineSpace)
    }

    /// Builds a plain monospaced `AttributedString` for a slice of raw lines in a single allocation (used for
    /// instant frame-1 rendering of large code fences while background syntax highlighting runs).
    public static func plainAttributedLines(
        _ lines: ArraySlice<Substring>,
        fontSize: CGFloat = 12,
        blankLineSpace: Bool = true
    ) -> AttributedString {
        guard !lines.isEmpty else { return AttributedString() }
        var estimatedBytes = lines.count
        for line in lines {
            estimatedBytes += max(blankLineSpace ? 1 : 0, line.utf8.count)
        }
        var fullText = ""
        fullText.reserveCapacity(estimatedBytes)
        for (idx, line) in lines.enumerated() {
            if idx > 0 {
                fullText.append("\n")
            }
            if line.isEmpty {
                if blankLineSpace {
                    fullText.append(" ")
                }
            } else {
                fullText.append(contentsOf: line)
            }
        }
        let mutable = NSMutableAttributedString(
            string: fullText,
            attributes: plainAttributes(fontSize: fontSize)
        )
        return AttributedString(mutable)
    }

    /// Builds a multi-line syntax-highlighted `AttributedString` for compact inline code blocks.
    public static func attributedCode(_ code: String, language: String?, fontSize: CGFloat = 12) -> AttributedString {
        let lines = MorphSyntaxHighlighter.tokenize(code, language: language)
        return attributedLines(lines[...], fontSize: fontSize, blankLineSpace: false)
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
}
