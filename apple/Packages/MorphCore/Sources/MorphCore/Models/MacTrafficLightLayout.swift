import Foundation

/// Pure coordinate calculation for custom-inset macOS traffic light buttons in `.hiddenTitleBar` windows,
/// keeping the window controls vertically centered with the custom SwiftUI header bar and concentrically
/// inset from the window's top-left corner.
public struct MacTrafficLightLayout: Equatable, Sendable {
    public struct Point: Equatable, Sendable {
        public let x: Double
        public let y: Double

        public init(x: Double, y: Double) {
            self.x = x
            self.y = y
        }
    }

    public struct ButtonMetric: Equatable, Sendable {
        public let nativeOriginX: Double
        public let width: Double
        public let height: Double

        public init(nativeOriginX: Double, width: Double, height: Double) {
            self.nativeOriginX = nativeOriginX
            self.width = width
            self.height = height
        }
    }

    public struct Result: Equatable, Sendable {
        /// Target button origins in the titlebar view's coordinate space, in the same order as input metrics.
        public let origins: [Point]
        /// Horizontal distance from the window's leading edge to the close button's leading edge.
        public let leadingInset: Double
        /// Vertical distance from the window's top edge to the button row's top edge.
        public let topInset: Double
        /// Trailing X coordinate of the rightmost traffic light button in window coordinates.
        public let trailingEdge: Double

        public init(origins: [Point], leadingInset: Double, topInset: Double, trailingEdge: Double) {
            self.origins = origins
            self.leadingInset = leadingInset
            self.topInset = topInset
            self.trailingEdge = trailingEdge
        }
    }

    /// Standard macOS custom header height (`MorphRootView.headerHeight`).
    public static let defaultHeaderHeight: Double = 40
    /// Horizontal space reserved at the leading edge of custom headers to clear the inset traffic lights.
    public static let defaultReservedLeadingWidth: Double = 78

    /// Computes vertically centered, corner-balanced button origins inside AppKit's titlebar view.
    ///
    /// - Parameters:
    ///   - headerHeight: Height of the custom SwiftUI header bar whose center the traffic lights align with.
    ///   - titlebarHeight: Actual height of AppKit's `NSTitlebarView` (`bounds.height`).
    ///   - titlebarIsFlipped: Whether `NSTitlebarView.isFlipped` is `true` (top-down) or `false` (bottom-up).
    ///   - buttons: Ordered traffic light button metrics (close, miniaturize, zoom), preserving AppKit's native spacing.
    ///   - leadingInsetOverride: Optional explicit leading inset; defaults to `topInset` so the close button sits concentrically inside the top-left corner.
    ///   - isFullScreen: Returns `nil` in native full-screen mode so macOS manages the full-screen toolbar buttons untouched.
    public static func resolve(
        headerHeight: Double = defaultHeaderHeight,
        titlebarHeight: Double,
        titlebarIsFlipped: Bool,
        buttons: [ButtonMetric],
        leadingInsetOverride: Double? = nil,
        isFullScreen: Bool = false
    ) -> Result? {
        guard !isFullScreen,
              let reference = buttons.first,
              headerHeight > 0,
              titlebarHeight > 0,
              reference.width > 0,
              reference.height > 0 else {
            return nil
        }

        let maxTopInset = max(0, titlebarHeight - reference.height)
        let rawTopInset = (headerHeight - reference.height) / 2.0
        let topInset = min(maxTopInset, max(0, rawTopInset))
        let leadingInset = max(0, leadingInsetOverride ?? topInset)
        let baseNativeX = reference.nativeOriginX

        var origins: [Point] = []
        origins.reserveCapacity(buttons.count)
        var trailingEdge = leadingInset

        for button in buttons {
            let offsetX = max(0, button.nativeOriginX - baseNativeX)
            let x = leadingInset + offsetX
            let buttonMaxTop = max(0, titlebarHeight - button.height)
            let buttonTopInset = min(buttonMaxTop, max(0, topInset + (reference.height - button.height) / 2.0))
            let y = titlebarIsFlipped ? buttonTopInset : (titlebarHeight - buttonTopInset - button.height)
            origins.append(Point(x: x, y: y))
            trailingEdge = max(trailingEdge, x + button.width)
        }

        return Result(
            origins: origins,
            leadingInset: leadingInset,
            topInset: topInset,
            trailingEdge: trailingEdge
        )
    }
}
