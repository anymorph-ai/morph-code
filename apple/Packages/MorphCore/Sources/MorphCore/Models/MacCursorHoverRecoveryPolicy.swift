import Foundation

/// Pure state machine governing when macOS Morph should call `NSCursor.setHiddenUntilMouseMoves(false)`
/// (`SLSRevealCursor`) so SwiftUI `.onHover` never gets stuck disabled after text input.
///
/// AppKit's `NSTextView.keyDown(with:)` calls `NSCursor.setHiddenUntilMouseMoves(true)` (`SLSObscureCursor`),
/// setting SkyLight's cursor-obscured flag (`CGSScoreboard[+0x30]`). When that flag remains set across
/// subsequent mouse movement inside the window, `SwiftUI.NSHostingView.handleHover` checks `[NSCursor _isHidden]`
/// (`!SLCursorIsVisible()`) and drops every `.onHover` update across all hosting views until focus leaves the
/// app or `SLSRevealCursor` runs.
public struct MacCursorHoverRecoveryPolicy: Equatable, Sendable {
    public struct Point: Equatable, Sendable {
        public var x: Double
        public var y: Double

        public init(x: Double, y: Double) {
            self.x = x
            self.y = y
        }

        public func distance(to other: Point) -> Double {
            hypot(x - other.x, y - other.y)
        }
    }

    public enum PointerEventKind: Equatable, Sendable {
        case mouseMoved
        case mouseEntered
        case mouseExited
        case mouseDown
        case scrollWheel
    }

    /// Minimum pointer travel (points) required before a `.mouseMoved` event right after `keyDown`
    /// counts as deliberate movement rather than a same-tick coalesced jitter event.
    public static let minimumMoveDistance: Double = 0.5

    /// Delay after `keyDown` before firing one follow-up settle reveal on pointer movement, catching
    /// asynchronous IME / `NSTextInputContext` commits that obscure the cursor after the initial `keyDown`.
    public static let settleConfirmInterval: TimeInterval = 0.15

    /// Low-frequency self-heal interval during active pointer movement in case the cursor became obscured
    /// outside local `.keyDown` events (e.g. system IME panel, WKWebView, or window activation race).
    public static let activeMoveFallbackInterval: TimeInterval = 0.75

    public private(set) var cursorPotentiallyObscured: Bool = true
    public private(set) var lastObscureTimestamp: TimeInterval = -.infinity
    public private(set) var lastObscureMouseLocation: Point? = nil
    public private(set) var didImmediateReveal: Bool = false
    public private(set) var didSettleReveal: Bool = false
    public private(set) var lastRevealTimestamp: TimeInterval = -.infinity

    public init() {}

    /// Records a local `.keyDown` event that may invoke `NSCursor.setHiddenUntilMouseMoves(true)` inside AppKit.
    /// Does not reveal the cursor during typing so macOS's hide-cursor-while-typing behavior stays intact.
    public mutating func recordKeyDown(timestamp: TimeInterval, mouseLocation: Point) {
        cursorPotentiallyObscured = true
        lastObscureTimestamp = timestamp
        lastObscureMouseLocation = mouseLocation
        didImmediateReveal = false
        didSettleReveal = false
    }

    /// Records app activation or key-window transitions where cursor visibility state may be stale.
    public mutating func recordWindowActivation(timestamp: TimeInterval) {
        cursorPotentiallyObscured = true
        lastObscureTimestamp = timestamp
        lastObscureMouseLocation = nil
        didImmediateReveal = false
        didSettleReveal = false
    }

    /// Records an explicit post-submit reveal (`Return` / `⌘Return`), arming one confirmation reveal on the
    /// next pointer event while avoiding redundant reveals during stationary idle.
    public mutating func recordPromptSubmitReveal(timestamp: TimeInterval) {
        cursorPotentiallyObscured = true
        lastObscureTimestamp = timestamp
        lastObscureMouseLocation = nil
        didImmediateReveal = false
        didSettleReveal = false
        lastRevealTimestamp = timestamp
    }

    /// Returns `true` when the app should call `NSCursor.setHiddenUntilMouseMoves(false)` before AppKit
    /// dispatches this pointer event to `NSWindow` / `NSHostingView`.
    public mutating func shouldRevealOnPointerEvent(
        kind: PointerEventKind,
        timestamp: TimeInterval,
        mouseLocation: Point
    ) -> Bool {
        if cursorPotentiallyObscured {
            // For mouseMoved right after a keyDown, ignore stale pre-keyDown timestamps or sub-pixel
            // stationary jitter so we don't prematurely consume the immediate reveal before the user moves.
            if kind == .mouseMoved, let keyPoint = lastObscureMouseLocation {
                if timestamp < lastObscureTimestamp {
                    return false
                }
                if keyPoint.distance(to: mouseLocation) < Self.minimumMoveDistance {
                    return false
                }
            }

            if !didImmediateReveal {
                didImmediateReveal = true
                if lastObscureMouseLocation == nil {
                    // Activation/launch/post-submit reveal does not need an async IME settle pass.
                    didSettleReveal = true
                    cursorPotentiallyObscured = false
                }
                lastRevealTimestamp = timestamp
                return true
            }

            if !didSettleReveal {
                if timestamp - lastObscureTimestamp >= Self.settleConfirmInterval {
                    didSettleReveal = true
                    cursorPotentiallyObscured = false
                    lastRevealTimestamp = timestamp
                    return true
                }
                return false
            }

            cursorPotentiallyObscured = false
        }

        // Low-frequency fallback while pointer is actively moving/entering/clicking/scrolling.
        if timestamp - lastRevealTimestamp >= Self.activeMoveFallbackInterval {
            lastRevealTimestamp = timestamp
            return true
        }
        return false
    }
}
