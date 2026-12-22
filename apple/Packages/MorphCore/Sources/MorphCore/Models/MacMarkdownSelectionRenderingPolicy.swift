import CoreGraphics
import Foundation

/// Aligns TextKit 1 selection highlight geometry to the backing pixel grid and expands partial view invalidations
/// on macOS so `MorphMarkdownNSTextView` does not leave 1-pixel horizontal selection artifacts after dragging.
///
/// When `NSLayoutManager.drawBackground(forGlyphRange:at:)` draws to screen on macOS, AppKit integralizes selection
/// rects to whole 1.0-point window coordinates before calling `fillBackgroundRectArray`. When a text view sits on a
/// fractional Retina offset (such as `.5pt` inside SwiftUI) or uses fractional line spacing (such as `.body`'s `6.5pt`),
/// that 1.0-point rounding expands selection rects up to `0.5pt` (1 Retina pixel) outside the line fragment bounds —
/// both creating 1pt overlap seams between adjacent rects and painting outside the exact `rectArray` bounds that
/// `NSTextView.setNeedsDisplay(_:avoidAdditionalLayout:)` later invalidates when the selection shrinks or clears.
public enum MacMarkdownSelectionRenderingPolicy {
    /// Returns the first non-empty selected range that fully covers `characterRange`.
    public static func matchingSelectionRange(
        for characterRange: NSRange,
        in selectedRanges: [NSRange]
    ) -> NSRange? {
        guard characterRange.location != NSNotFound, characterRange.length > 0 else {
            return nil
        }
        let end = NSMaxRange(characterRange)
        return selectedRanges.first { range in
            range.location != NSNotFound
                && range.length > 0
                && range.location <= characterRange.location
                && end <= NSMaxRange(range)
        }
    }

    /// Translates raw `NSLayoutManager.rectArray` rectangles by `origin` and snaps each edge to the nearest
    /// backing pixel (`1 / pixelScale`). Using nearest-pixel rounding keeps shared boundaries between adjacent
    /// lines identical (zero overlap seam, zero gap) and prevents bleeding outside line fragment bounds.
    public static func pixelAlignedSelectionRects(
        _ rawRects: [CGRect],
        origin: CGPoint,
        pixelScale: CGFloat
    ) -> [CGRect] {
        let scale = pixelScale.isFinite && pixelScale >= 1 ? pixelScale : 1
        var aligned: [CGRect] = []
        aligned.reserveCapacity(rawRects.count)

        for raw in rawRects {
            guard !raw.isNull,
                  !raw.isEmpty,
                  raw.origin.x.isFinite,
                  raw.origin.y.isFinite,
                  raw.size.width.isFinite,
                  raw.size.height.isFinite else {
                continue
            }
            let minX = ((raw.origin.x + origin.x) * scale).rounded() / scale
            let maxX = ((raw.origin.x + raw.size.width + origin.x) * scale).rounded() / scale
            let minY = ((raw.origin.y + origin.y) * scale).rounded() / scale
            let maxY = ((raw.origin.y + raw.size.height + origin.y) * scale).rounded() / scale
            let width = maxX - minX
            let height = maxY - minY
            guard width > 0, height > 0 else { continue }
            aligned.append(CGRect(x: minX, y: minY, width: width, height: height))
        }

        return aligned
    }

    /// Expands finite partial dirty rects by `margin` points (clamped to `bounds` when non-empty) while leaving
    /// AppKit's full-view sentinel rects (`NSRect.infinite` / `CGFloat.greatestFiniteMagnitude`) untouched.
    public static func expandedInvalidationRect(
        _ rect: CGRect,
        bounds: CGRect,
        margin: CGFloat = 1
    ) -> CGRect {
        guard !rect.isNull,
              !rect.isEmpty,
              rect.origin.x.isFinite,
              rect.origin.y.isFinite,
              rect.size.width.isFinite,
              rect.size.height.isFinite,
              rect.size.width < 1_000_000,
              rect.size.height < 1_000_000 else {
            return rect
        }
        let safeMargin = margin.isFinite && margin > 0 ? margin : 0
        guard safeMargin > 0 else { return rect }
        let expanded = rect.insetBy(dx: -safeMargin, dy: -safeMargin)
        guard !bounds.isNull,
              !bounds.isEmpty,
              bounds.origin.x.isFinite,
              bounds.origin.y.isFinite,
              bounds.size.width.isFinite,
              bounds.size.height.isFinite else {
            return expanded
        }
        let clamped = expanded.intersection(bounds)
        return clamped.isNull ? rect : clamped
    }
}
