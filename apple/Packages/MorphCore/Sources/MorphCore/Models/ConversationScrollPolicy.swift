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

        /// Scroll offset in content coordinates (`visibleRect.minY`), invariant to `topInset` changes.
        public var visibleTop: Double {
            offset + topInset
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
        case jumpToTop
        case animateToTop
    }

    /// Within this distance of the bottom the view rests on the latest message. Absorbs rounding and bounce.
    public static let bottomTolerance: Double = 4
    /// Scrolling down to within this distance of the bottom picks following up again.
    public static let resumeSlack: Double = 40
    /// Minimum pixel delta treated as a meaningful geometry or scroll movement.
    public static let motionEpsilon: Double = 0.5
    /// Minimum target-bottom delta before re-targeting an active animated submit scroll.
    public static let retargetThreshold: Double = 1.0
    /// Maximum consecutive settle retries when a programmatic `.jumpToBottom` lands short without a layout change.
    public static let maxBottomSettleRetries: Int = 3
    /// Duration of the smooth submit glide (`AnymorphMotion.submit` = 0.30s + one frame slack) during which
    /// additional geometry ticks must not restart the running spring or snap-cancel it.
    public static let submitGlideDuration: TimeInterval = 0.32

    public private(set) var followsLatest: Bool = true
    public private(set) var animateScrollUntil: Date = .distantPast
    public private(set) var activeSubmitAnimationUntil: Date = .distantPast
    public private(set) var suppressFollowUntil: Date = .distantPast
    /// Short window after opening or switching conversations during which non-interactive layout growth
    /// (e.g. WebKit height measurement or LazyVStack row materialization) must not disengage bottom-following.
    public private(set) var initialSettleUntil: Date = .distantPast
    public private(set) var isHistoryPrependInProgress: Bool = false
    public private(set) var lastAnimatedTargetBottom: Double?
    public private(set) var lastMetrics: Metrics?
    public private(set) var pendingBottomSettleRetries: Int = 0

    /// True when the floating "jump to latest" button should be displayed (scrolled away from bottom in a scrollable view).
    public var showsJumpToLatestButton: Bool {
        guard !followsLatest else { return false }
        guard let lastMetrics else { return false }
        return lastMetrics.distanceFromBottom > Self.bottomTolerance
    }

    /// True when iOS `ScrollView` should synchronously keep its bottom edge anchored across container/inset/content
    /// size changes (safe-area settling on `NavigationStack` push, composer height, async hydration, streaming).
    /// Disarms when the member scrolls away, during history prepend, or while an animated prompt-submit glide is
    /// waiting/running so the submit spring glides smoothly instead of snapping.
    public func shouldAnchorSizeChangesToBottom(now: Date = Date(), reduceMotion: Bool) -> Bool {
        guard followsLatest,
              !isHistoryPrependInProgress,
              now >= suppressFollowUntil else {
            return false
        }
        if !reduceMotion && (now < animateScrollUntil || now < activeSubmitAnimationUntil) {
            return false
        }
        return true
    }

    public init() {}

    /// Switching to another conversation always lands on its latest message immediately.
    public mutating func conversationChanged(now: Date = Date(), settleWindow: TimeInterval = 0.75) -> Command {
        followsLatest = true
        animateScrollUntil = .distantPast
        activeSubmitAnimationUntil = .distantPast
        suppressFollowUntil = .distantPast
        initialSettleUntil = now.addingTimeInterval(max(0, settleWindow))
        isHistoryPrependInProgress = false
        lastAnimatedTargetBottom = nil
        lastMetrics = nil
        pendingBottomSettleRetries = Self.maxBottomSettleRetries
        return .jumpToBottom
    }

    /// Disengages bottom-following while older history is loading so short rooms never snap back to the bottom
    /// when prepended messages expand `contentHeight`.
    public mutating func setHistoryPrependInProgress(
        _ inProgress: Bool,
        now: Date = Date(),
        graceDuration: TimeInterval = 0.6
    ) {
        isHistoryPrependInProgress = inProgress
        if inProgress {
            followsLatest = false
            animateScrollUntil = .distantPast
            activeSubmitAnimationUntil = .distantPast
            initialSettleUntil = .distantPast
            lastAnimatedTargetBottom = nil
            pendingBottomSettleRetries = 0
        } else {
            suppressFollowUntil = max(suppressFollowUntil, now.addingTimeInterval(graceDuration))
        }
    }

    /// Suppresses automatic bottom-following when anchoring the viewport onto an older message after history prepend.
    public mutating func pauseFollowForAnchor(now: Date = Date(), duration: TimeInterval = 0.6) {
        followsLatest = false
        animateScrollUntil = .distantPast
        activeSubmitAnimationUntil = .distantPast
        initialSettleUntil = .distantPast
        lastAnimatedTargetBottom = nil
        pendingBottomSettleRetries = 0
        suppressFollowUntil = max(suppressFollowUntil, now.addingTimeInterval(duration))
    }

    /// Prompt submission arms the smooth scroll window. If the member was scrolled up, scrolling down begins
    /// right away; if already at the bottom, waits for the new message's geometry so only one animation runs.
    public mutating func submitTriggered(
        now: Date,
        animationWindow: TimeInterval = 0.45,
        reduceMotion: Bool
    ) -> Command {
        followsLatest = true
        suppressFollowUntil = .distantPast
        isHistoryPrependInProgress = false
        if reduceMotion {
            animateScrollUntil = .distantPast
            activeSubmitAnimationUntil = .distantPast
            lastAnimatedTargetBottom = nil
            pendingBottomSettleRetries = Self.maxBottomSettleRetries
            return .jumpToBottom
        }
        pendingBottomSettleRetries = 0
        if let last = lastMetrics, last.distanceFromBottom > Self.bottomTolerance {
            animateScrollUntil = .distantPast
            activeSubmitAnimationUntil = now.addingTimeInterval(Self.submitGlideDuration)
            lastAnimatedTargetBottom = last.bottomOffset
            return .animateToBottom
        }
        animateScrollUntil = now.addingTimeInterval(animationWindow)
        activeSubmitAnimationUntil = .distantPast
        lastAnimatedTargetBottom = nil
        return .none
    }

    /// Tapping the floating "jump to latest" button resumes following and glides down.
    public mutating func jumpToLatestTapped(reduceMotion: Bool) -> Command {
        followsLatest = true
        animateScrollUntil = .distantPast
        activeSubmitAnimationUntil = .distantPast
        suppressFollowUntil = .distantPast
        isHistoryPrependInProgress = false
        lastAnimatedTargetBottom = nil
        pendingBottomSettleRetries = reduceMotion ? Self.maxBottomSettleRetries : 0
        return reduceMotion ? .jumpToBottom : .animateToBottom
    }

    /// Jumps to the top edge of the conversation (e.g. macOS ⌘↑), disengaging bottom-following immediately
    /// so streaming growth or layout settles never drag the viewport back down.
    /// No-ops on non-scrollable conversations so future messages continue following automatically.
    public mutating func jumpToTopRequested(
        now: Date = Date(),
        reduceMotion: Bool,
        suppressDuration: TimeInterval = 0.35
    ) -> Command {
        if let last = lastMetrics,
           last.visibleTop <= Self.motionEpsilon,
           last.distanceFromBottom <= Self.bottomTolerance {
            return .none
        }
        followsLatest = false
        animateScrollUntil = .distantPast
        activeSubmitAnimationUntil = .distantPast
        initialSettleUntil = .distantPast
        lastAnimatedTargetBottom = nil
        pendingBottomSettleRetries = 0
        suppressFollowUntil = max(suppressFollowUntil, now.addingTimeInterval(suppressDuration))
        return reduceMotion ? .jumpToTop : .animateToTop
    }

    /// Checks whether the viewport still needs a snap to the bottom after a deferred settle tick
    /// (for example after an iOS `NavigationStack` push transition or multi-pass `VStack` layout).
    public mutating func settleIfNeeded(
        now: Date,
        isUserInteracting: Bool,
        isProgrammaticAnimating: Bool,
        reduceMotion: Bool
    ) -> Command {
        guard followsLatest,
              !isHistoryPrependInProgress,
              now >= suppressFollowUntil,
              !isUserInteracting,
              !isProgrammaticAnimating,
              let last = lastMetrics,
              last.distanceFromBottom > Self.bottomTolerance
        else {
            return .none
        }
        if !reduceMotion && (now < animateScrollUntil || now < activeSubmitAnimationUntil) {
            return .none
        }
        return .jumpToBottom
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
        let isInitialGeometry = (lastMetrics == nil)
        lastMetrics = new

        let contentChanged = abs(old.contentHeight - new.contentHeight) > Self.motionEpsilon
        let contentShrank = new.contentHeight < old.contentHeight - Self.motionEpsilon
        let containerChanged = abs(old.containerHeight - new.containerHeight) > Self.motionEpsilon
        let insetChanged = abs(old.topInset - new.topInset) > Self.motionEpsilon
            || abs(old.bottomInset - new.bottomInset) > Self.motionEpsilon
        let layoutChanged = contentChanged || containerChanged || insetChanged
        // Only content shrinkage, container resize, or inset adjustments can legitimately clamp `visibleTop` upward;
        // pure content growth during streaming cannot push the viewport upward on its own, so an upward move in the
        // same frame (e.g. macOS discrete mouse wheel) must immediately disengage auto-follow.
        let canClampUpward = contentShrank || containerChanged || insetChanged

        // Measure vertical motion in content space (`offset + topInset`) so iOS safe-area `topInset` settling
        // on NavigationStack push is never mistaken for an upward scroll by the member.
        let moved = new.visibleTop - old.visibleTop

        if isHistoryPrependInProgress || now < suppressFollowUntil {
            pendingBottomSettleRetries = 0
            if isUserInteracting && moved > Self.motionEpsilon && new.distanceFromBottom <= Self.bottomTolerance {
                followsLatest = true
                suppressFollowUntil = .distantPast
            } else {
                followsLatest = false
            }
            return .none
        }

        if isUserInteracting && moved < -Self.motionEpsilon {
            // The member actively scrolled upward (including from within `bottomTolerance` or bottom overscroll):
            // stop following immediately and cancel any submit glide.
            followsLatest = false
            animateScrollUntil = .distantPast
            activeSubmitAnimationUntil = .distantPast
            initialSettleUntil = .distantPast
            lastAnimatedTargetBottom = nil
            pendingBottomSettleRetries = 0
        } else if new.distanceFromBottom <= Self.bottomTolerance {
            followsLatest = true
            pendingBottomSettleRetries = 0
        } else if moved < -Self.motionEpsilon && !canClampUpward && !isProgrammaticAnimating {
            let isNonInteractiveInitialLayoutDrift = contentChanged && now < initialSettleUntil
            if !isNonInteractiveInitialLayoutDrift {
                // Upward jump not caused by upward layout clamping (e.g. Find, discrete mouse wheel during streaming).
                followsLatest = false
                animateScrollUntil = .distantPast
                activeSubmitAnimationUntil = .distantPast
                initialSettleUntil = .distantPast
                lastAnimatedTargetBottom = nil
                pendingBottomSettleRetries = 0
            }
        } else if moved > Self.motionEpsilon && new.distanceFromBottom < Self.resumeSlack {
            followsLatest = true
        }

        // Never snap to bottom while the member is actively touching or coasting on the trackpad/touchscreen;
        // once interaction finishes, `settleIfNeeded` catches up if `followsLatest` is still true.
        guard !isUserInteracting else { return .none }

        let shouldRetrySettle = !layoutChanged
            && !isInitialGeometry
            && !isProgrammaticAnimating
            && pendingBottomSettleRetries > 0
        guard (layoutChanged || isInitialGeometry || shouldRetrySettle), followsLatest else { return .none }

        // Already resting on the latest message (or content does not overflow the viewport).
        guard new.distanceFromBottom > Self.bottomTolerance else {
            pendingBottomSettleRetries = 0
            return .none
        }

        if !reduceMotion {
            // Consume the submit window on the first layout pass that grows past the bottom so exactly one
            // spring glide runs; subsequent inset shrinks or early streaming deltas during that glide do not
            // restart the spring (which visibly stutters / double-rises on macOS NSScrollView).
            if now < animateScrollUntil {
                animateScrollUntil = .distantPast
                activeSubmitAnimationUntil = now.addingTimeInterval(Self.submitGlideDuration)
                lastAnimatedTargetBottom = new.bottomOffset
                pendingBottomSettleRetries = 0
                return .animateToBottom
            }
            if now < activeSubmitAnimationUntil {
                return .none
            }
        }

        activeSubmitAnimationUntil = .distantPast
        lastAnimatedTargetBottom = nil
        if layoutChanged || isInitialGeometry {
            pendingBottomSettleRetries = Self.maxBottomSettleRetries
        } else {
            pendingBottomSettleRetries = max(0, pendingBottomSettleRetries - 1)
        }
        return .jumpToBottom
    }
}
