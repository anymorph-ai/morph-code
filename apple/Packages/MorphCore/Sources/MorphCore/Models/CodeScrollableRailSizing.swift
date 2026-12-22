import CoreGraphics

/// Pure single-pass sizing helper for bounded vertical scroll rails (`CodeScrollableRail`) so toggled tool groups
/// hug short content immediately on frame 1 while capping overflowing groups at `maxHeight`.
public enum CodeScrollableRailSizing {
    public static func resolvedCap(proposedHeight: CGFloat?, maxHeight: CGFloat) -> CGFloat {
        let safeMax = maxHeight.isFinite ? max(0, maxHeight) : 0
        if let proposedHeight, proposedHeight.isFinite {
            return min(max(0, proposedHeight), safeMax)
        }
        return safeMax
    }

    public static func resolvedSize(
        proposedWidth: CGFloat?,
        proposedHeight: CGFloat?,
        naturalWidth: CGFloat,
        naturalHeight: CGFloat,
        maxHeight: CGFloat
    ) -> CGSize {
        let cap = resolvedCap(proposedHeight: proposedHeight, maxHeight: maxHeight)
        let width: CGFloat
        if let proposedWidth, proposedWidth.isFinite {
            width = max(0, proposedWidth)
        } else if naturalWidth.isFinite {
            width = max(0, naturalWidth)
        } else {
            width = 0
        }
        let height: CGFloat
        if naturalHeight.isFinite {
            height = min(max(0, naturalHeight), cap)
        } else {
            height = cap
        }
        return CGSize(width: width, height: height)
    }
}
