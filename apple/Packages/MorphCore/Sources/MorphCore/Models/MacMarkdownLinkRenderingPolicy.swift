import Foundation

/// Resolves temporary drawing attributes for `MorphMarkdownLayoutManager` on macOS so static CoreAnimation
/// tile rendering (`textContainer.textView == nil`) matches live `MorphMarkdownNSTextView` rendering.
///
/// When a `NSLayoutManager` draws `.link` runs without an attached `NSTextView`, AppKit merges default link
/// overrides (`NSColor.linkColor` and `NSUnderlineStyle.single`) into the temporary attributes passed to
/// `layoutManager(_:shouldUseTemporaryAttributes:forDrawingToScreen:atCharacterIndex:effectiveRange:)`.
/// Stripping those fallback overrides and returning only explicit temporary attributes (such as active Find
/// highlight ink) keeps file links un-underlined in `AnymorphColor.fgLink` across tile/textView transitions.
public enum MacMarkdownLinkRenderingPolicy {
    public struct Resolution {
        public let attributes: [NSAttributedString.Key: Any]?
        public let effectiveRange: NSRange?

        public init(attributes: [NSAttributedString.Key: Any]?, effectiveRange: NSRange?) {
            self.attributes = attributes
            self.effectiveRange = effectiveRange
        }
    }

    public static func resolveTemporaryAttributes(
        proposed proposedAttributes: [NSAttributedString.Key: Any],
        drawingToScreen: Bool,
        hasAttachedTextView: Bool,
        hasLinkAtCharacter: @autoclosure () -> Bool,
        proposedRange: NSRange?,
        explicitTemporaryAttributes: () -> (attributes: [NSAttributedString.Key: Any], range: NSRange)
    ) -> Resolution {
        guard drawingToScreen else {
            return Resolution(attributes: nil, effectiveRange: proposedRange)
        }
        guard !proposedAttributes.isEmpty,
              !hasAttachedTextView,
              hasLinkAtCharacter() else {
            return Resolution(attributes: proposedAttributes, effectiveRange: proposedRange)
        }
        let explicit = explicitTemporaryAttributes()
        let clippedRange: NSRange?
        if let proposedRange, explicit.range.length > 0 {
            let intersection = NSIntersectionRange(proposedRange, explicit.range)
            clippedRange = intersection.length > 0 ? intersection : proposedRange
        } else {
            clippedRange = proposedRange
        }
        return Resolution(
            attributes: explicit.attributes.isEmpty ? nil : explicit.attributes,
            effectiveRange: clippedRange
        )
    }
}
