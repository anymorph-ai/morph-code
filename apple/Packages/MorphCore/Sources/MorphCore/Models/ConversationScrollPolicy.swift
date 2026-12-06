import Foundation

/// Pure state machine behind `MorphConversationScroll`.
///
/// Tracks whether the viewport should follow new messages at the bottom and decides when layout changes
/// should animate smoothly (during a prompt submission) or snap immediately (while streaming), without
/// restarting a running spring scroll animation on every geometry tick or losing follow state when a
/// multi-line composer collapses back to one line.
public struct ConversationScrollPolicy: Equatable, Sendable {
    public struct Metrics: Equatable, Sendable {
        public var contentHeight: Double
        public var containerHeight: Double
        public var topInset: Double
        public var bottomInset: Double
        public var offset: Double
        public var distanceFromBottom: Double

        public init(
            contentHeight: Double,
            containerHeight: Double,
            topInset: Double = 0,
            bottomInset: Double = 0,
            offset: Double,
            distanceFromBottom: Double? = nil
        ) {
            self.contentHeight = contentHeight
            self.containerHeight = containerHeight
            self.topInset = topInset
            self.bottomInset = bottomInset
            self.offset = offset
            self.distanceFromBottom = distanceFromBottom ?? (contentHeight - (offset + topInset + containerHeight))
        }

        /// The vertical scroll offset that rests flush against the latest message.
        public var bottomOffset: Double {
            max(-topInset, contentHeight - topInset - containerHeight)
        }
    }

    public enum Command: Equatable, Sendable {
        case none
        case jumpToBottom
        case animateToBottom
    }

    /// Within this distance of the bottom the view rests on the latest message. Absorbs rounding and bounce.
    public static let bottomTolerance: Double = 4
    /// Scrolling down to within this distance of the bottom picks following up again.
    public static let resumeSlack: Double = 40
    /// Minimum pixel delta treated as a meaningful geometry or scroll movement.
    public static let motionEpsilon: Double = 0.5
    /// Minimum target-bottom delta before re-targeting an active animated submit scroll.
    public static let retargetThreshold: Double = 1.0

    public private(set) var followsLatest: Bool = true
    public private(set) var animateScrollUntil: Date = .distantPast
    public private(set) var lastAnimatedTargetBottom: Double?
    public private(set) var lastMetrics: Metrics?

    public init() {}

    /// Switching to another conversation always lands on its latest message immediately.
    public mutating func conversationChanged() -> Command {
        followsLatest = true
        animateScrollUntil = .distantPast
        lastAnimatedTargetBottom = nil
        lastMetrics = nil
        return .jumpToBottom
    }

    /// Prompt submission arms the smooth scroll window. If the member was scrolled up, scrolling down begins
    /// right away; if already at the bottom, waits for the new message's geometry so only one animation runs.
    public mutating func submitTriggered(
        now: Date,
        animationWindow: TimeInterval = 0.45,
        reduceMotion: Bool
    ) -> Command {
        followsLatest = true
        if reduceMotion {
            animateScrollUntil = .distantPast
            lastAnimatedTargetBottom = nil
            return .jumpToBottom
        }
        animateScrollUntil = now.addingTimeInterval(animationWindow)
        if let last = lastMetrics, last.distanceFromBottom > Self.bottomTolerance {
            lastAnimatedTargetBottom = last.bottomOffset
            return .animateToBottom
        }
        lastAnimatedTargetBottom = nil
        return .none
    }

    /// Tapping the floating "jump to latest" button resumes following and glides down.
    public mutating func jumpToLatestTapped(reduceMotion: Bool) -> Command {
        followsLatest = true
        animateScrollUntil = .distantPast
        lastAnimatedTargetBottom = nil
        return reduceMotion ? .jumpToBottom : .animateToBottom
    }

    /// Processes a scroll-geometry change and returns the scroll command (if any) to execute.
    public mutating func geometryChanged(
        from old: Metrics,
        to new: Metrics,
        now: Date,
        isUserInteracting: Bool,
        isProgrammaticAnimating: Bool,
        reduceMotion: Bool
    ) -> Command {
        lastMetrics = new

        let moved = new.offset - old.offset
        let viewportGrew = (new.containerHeight - old.containerHeight) > Self.motionEpsilon
            || (old.bottomInset - new.bottomInset) > Self.motionEpsilon

        if new.distanceFromBottom <= Self.bottomTolerance {
            followsLatest = true
        } else if isUserInteracting && moved < -Self.motionEpsilon {
            // The member actively scrolled upward: stop following immediately and cancel any submit glide.
            followsLatest = false
            animateScrollUntil = .distantPast
            lastAnimatedTargetBottom = nil
        } else if moved < -Self.motionEpsilon && !viewportGrew && !isProgrammaticAnimating {
            // Upward jump not explained by composer/shelf shrinking or programmatic scrolling (e.g. Find or wheel).
            followsLatest = false
            animateScrollUntil = .distantPast
            lastAnimatedTargetBottom = nil
        } else if moved > Self.motionEpsilon && new.distanceFromBottom < Self.resumeSlack {
            followsLatest = true
        }

        let contentChanged = abs(old.contentHeight - new.contentHeight) > Self.motionEpsilon
        let containerChanged = abs(old.containerHeight - new.containerHeight) > Self.motionEpsilon
        let insetChanged = abs(old.bottomInset - new.bottomInset) > Self.motionEpsilon
        let layoutChanged = contentChanged || containerChanged || insetChanged
        guard layoutChanged, followsLatest else { return .none }

        // Already resting on the latest message (or content does not overflow the viewport).
        guard new.distanceFromBottom > Self.bottomTolerance else { return .none }

        if !reduceMotion && now < animateScrollUntil {
            let target = new.bottomOffset
            if let prevTarget = lastAnimatedTargetBottom {
                // Skip restarting the spring animation for tiny sub-pixel adjustments or shrinking bottom insets
                // (e.g. shelf/attachment dismissal frames) while the edge-anchored scroll is already in flight.
                if abs(target - prevTarget) <= Self.retargetThreshold {
                    return .none
                }
                if !contentChanged && target <= prevTarget {
                    return .none
                }
            }
            lastAnimatedTargetBottom = target
            return .animateToBottom
        }

        lastAnimatedTargetBottom = nil
        return .jumpToBottom
    }
}
