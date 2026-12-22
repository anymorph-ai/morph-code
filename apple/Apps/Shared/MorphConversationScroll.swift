import SwiftUI
import MorphCore
#if os(macOS)
import AppKit
import QuartzCore
#else
import UIKit
import QuartzCore
#endif

/// Identifies which conversation surface owns a `MorphConversationScroll` so macOS keyboard edge-scroll
/// shortcuts (`⌘↑` / `⌘↓`) target only the active visible Morph Code conversation (main thread or Side Chat).
enum MorphConversationScrollScope: Equatable {
    case other
    case codePrimary
    case codeSideChat

    var isCodeConversation: Bool {
        self == .codePrimary || self == .codeSideChat
    }
}

#if os(macOS)
@MainActor
final class MorphMacConversationScrollRegistry {
    enum Edge {
        case top
        case bottom
    }

    private struct Entry {
        let scope: MorphConversationScrollScope
        weak var scrollView: NSScrollView?
        let isActiveCheck: () -> Bool
        let perform: (Edge) -> Bool
    }

    static let shared = MorphMacConversationScrollRegistry()
    private var entries: [ObjectIdentifier: Entry] = [:]

    func register(
        id: ObjectIdentifier,
        scope: MorphConversationScrollScope,
        scrollView: NSScrollView,
        isActiveCheck: @escaping () -> Bool,
        perform: @escaping (Edge) -> Bool
    ) {
        entries[id] = Entry(
            scope: scope,
            scrollView: scrollView,
            isActiveCheck: isActiveCheck,
            perform: perform
        )
    }

    func unregister(id: ObjectIdentifier) {
        entries.removeValue(forKey: id)
    }

    /// Scrolls the active visible Morph Code conversation in `window` to `edge`.
    /// When main thread and Side Chat are shown side by side, prefers the column holding `firstResponder`,
    /// then the column under the pointer, falling back to the primary conversation.
    func scrollCodeConversation(
        to edge: Edge,
        in window: NSWindow,
        preferSideChatOnly: Bool
    ) -> Bool {
        pruneReleasedEntries()
        let windowBounds = window.contentView.map { $0.convert($0.bounds, to: nil) }
            ?? NSRect(origin: .zero, size: window.frame.size)
        var candidates: [(entry: Entry, scrollView: NSScrollView, frameInWindow: NSRect)] = []
        for entry in entries.values {
            guard entry.scope.isCodeConversation,
                  !preferSideChatOnly || entry.scope == .codeSideChat,
                  let scrollView = entry.scrollView,
                  scrollView.window === window,
                  !scrollView.isHiddenOrHasHiddenAncestor,
                  entry.isActiveCheck(),
                  scrollView.bounds.width > 1,
                  scrollView.bounds.height > 1 else {
                continue
            }
            let frameInWindow = scrollView.convert(scrollView.bounds, to: nil)
            // Primary tabs and warm thread panes park off-screen at x = -100_000 instead of setting `isHidden`.
            guard frameInWindow.intersects(windowBounds) else { continue }
            candidates.append((entry, scrollView, frameInWindow))
        }
        guard !candidates.isEmpty else { return false }
        if candidates.count == 1 {
            return candidates[0].entry.perform(edge)
        }

        if let responderView = window.firstResponder as? NSView, responderView.window === window {
            if let direct = candidates.first(where: { responderView.isDescendant(of: $0.scrollView) }) {
                return direct.entry.perform(edge)
            }
            if responderView.bounds.width > 0 {
                let midX = responderView.convert(responderView.bounds, to: nil).midX
                if let columnMatch = candidates.first(where: { $0.frameInWindow.minX <= midX && midX <= $0.frameInWindow.maxX }) {
                    return columnMatch.entry.perform(edge)
                }
            }
        }

        let mouse = window.mouseLocationOutsideOfEventStream
        if let pointerHit = candidates.first(where: { $0.frameInWindow.contains(mouse) }) {
            return pointerHit.entry.perform(edge)
        }
        if let pointerColumn = candidates.first(where: { $0.frameInWindow.minX <= mouse.x && mouse.x <= $0.frameInWindow.maxX }) {
            return pointerColumn.entry.perform(edge)
        }
        if let primary = candidates.first(where: { $0.entry.scope == .codePrimary }) {
            return primary.entry.perform(edge)
        }
        return candidates[0].entry.perform(edge)
    }

    private func pruneReleasedEntries() {
        entries = entries.filter { $0.value.scrollView != nil }
    }
}
#endif

/// Keeps a conversation on its latest message the way a chat is expected to behave.
///
/// It opens at the bottom and stays there while an answer streams, an image loads, the keyboard comes up or the
/// composer grows. The moment the member scrolls up it stops following, and nothing that arrives afterwards moves the
/// view until the member scrolls back to the bottom or taps the round button. Sending a message and opening another
/// conversation always go to the latest message.
///
/// Whether the member scrolled is read from where the view went, never from why the layout changed: while an answer
/// streams, new content and a scroll arrive in the same step, and the scroll has to win. The owner of the scroll view
/// must not scroll to the bottom on new content itself, or it drags a member who is reading older messages back down.
/// When `animatedScrollTrigger` increments (on prompt submission), layout growth glides smoothly upward with
/// `AnymorphMotion.submit` instead of snapping, coalescing redundant geometry ticks so the spring never restarts.
struct MorphConversationScroll: ViewModifier {
    @MainActor
    @Observable
    fileprivate final class JumpToLatestState {
        var isVisible = false
    }

    /// Holds per-frame scroll metrics and phase outside SwiftUI `@State` so geometry ticks while scrolling never
    /// invalidate `MorphConversationScroll.body`; only transitions of `followsLatest` redraw the floating button.
    @MainActor
    fileprivate final class ScrollStateBox {
        var policy = ConversationScrollPolicy()
        var scrollPhase: ScrollPhase = .idle
        var settleTask: Task<Void, Never>?
        var restoreTask: Task<Void, Never>?
        var persistTask: Task<Void, Never>?
        var isRestoringOffset = false
        var transitionSettleDeadline: Date = .distantPast
        var lastActiveMetrics: ConversationScrollPolicy.Metrics?
        var reportedLiveScrolling = false
        #if os(macOS)
        weak var attachedScrollView: NSScrollView?
        var isLiveScrolling = false
        var isProgrammaticAnimating = false
        var isProgrammaticJump = false
        var animationGeneration: UInt64 = 0
        #else
        weak var attachedScrollView: UIScrollView?
        weak var attachedObserver: MorphIOSConversationScrollObserverView?
        var isActiveFlag = true
        var dynamicActiveCheck: (() -> Bool)?
        var reduceMotionFlag = false

        var isCurrentlyActive: Bool {
            isActiveFlag && (dynamicActiveCheck?() ?? true)
        }

        func shouldAnchorSizeChangesToBottom(now: Date = Date()) -> Bool {
            policy.shouldAnchorSizeChangesToBottom(now: now, reduceMotion: reduceMotionFlag)
        }
        #endif

        var isUserInteracting: Bool {
            #if os(macOS)
            if isLiveScrolling { return true }
            #else
            if let sv = attachedScrollView,
               sv.isTracking || sv.isDragging || sv.isDecelerating {
                return true
            }
            #endif
            switch scrollPhase {
            case .tracking, .interacting, .decelerating:
                return true
            case .idle, .animating:
                return false
            }
        }

        #if !os(macOS)
        init(isActive: Bool = true, dynamicActiveCheck: (() -> Bool)? = nil) {
            self.isActiveFlag = isActive
            self.dynamicActiveCheck = dynamicActiveCheck
        }
        #endif

        func cancelSettleTask() {
            settleTask?.cancel()
            settleTask = nil
        }

        func cancelRestoreTask() {
            restoreTask?.cancel()
            restoreTask = nil
            isRestoringOffset = false
        }

        func cancelPersistTask() {
            persistTask?.cancel()
            persistTask = nil
        }
    }

    private enum GeometrySnapshot: Equatable {
        case inactive
        case active(ConversationScrollPolicy.Metrics)
    }

    fileprivate static func quantize(_ value: CGFloat) -> Double {
        (Double(value) * 2.0).rounded() * 0.5
    }

    @Binding var position: ScrollPosition
    var conversationID: String
    var animatedScrollTrigger: Int = 0
    var pauseFollowTrigger: Int = 0
    var isHistoryPrependInProgress: Bool = false
    var isActive: Bool = true
    var scope: MorphConversationScrollScope = .other
    /// Optional dynamic active predicate used by macOS isolated `NSHostingView` warm panes so `body` does not
    /// observe `selectedCodeThreadId` while inactive scroll events are still ignored cleanly.
    var isActiveCheck: (() -> Bool)? = nil
    /// Optional per-conversation saved offset (> 0.5) to restore when returning to a room where the member scrolled up.
    var restoreOffsetProvider: ((String) -> CGFloat?)? = nil
    /// Optional callback reporting settled `(conversationID, isPinnedToBottom, offsetY)` off `@Observable`.
    var onScrollStateChange: ((String, Bool, CGFloat) -> Void)? = nil
    /// Optional callback invoked only on live-scroll start/end transitions (zero calls per scroll frame).
    var onLiveScrollChange: ((Bool) -> Void)? = nil
    @State private var box = ScrollStateBox()
    @State private var jumpState = JumpToLatestState()
    /// Starts `true` so a newly opened conversation lands flush at the bottom before layout/insets finish settling,
    /// then disarms once the member scrolls away or restores a scrolled-up offset.
    @State private var anchorToBottom: Bool
    #if !os(macOS)
    /// Keeps iOS `ScrollView` synchronously pinned to the bottom across safe-area inset settling on
    /// `NavigationStack` push, composer changes, and async message hydration so the viewport never renders
    /// off-bottom for a frame before jumping upward.
    @State private var anchorSizeChangesToBottom: Bool
    #endif
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        position: Binding<ScrollPosition>,
        conversationID: String = "",
        animatedScrollTrigger: Int = 0,
        pauseFollowTrigger: Int = 0,
        isHistoryPrependInProgress: Bool = false,
        isActive: Bool = true,
        scope: MorphConversationScrollScope = .other,
        isActiveCheck: (() -> Bool)? = nil,
        restoreOffsetProvider: ((String) -> CGFloat?)? = nil,
        onScrollStateChange: ((String, Bool, CGFloat) -> Void)? = nil,
        onLiveScrollChange: ((Bool) -> Void)? = nil
    ) {
        self._position = position
        self.conversationID = conversationID
        self.animatedScrollTrigger = animatedScrollTrigger
        self.pauseFollowTrigger = pauseFollowTrigger
        self.isHistoryPrependInProgress = isHistoryPrependInProgress
        self.isActive = isActive
        self.scope = scope
        self.isActiveCheck = isActiveCheck
        self.restoreOffsetProvider = restoreOffsetProvider
        self.onScrollStateChange = onScrollStateChange
        self.onLiveScrollChange = onLiveScrollChange
        let startsRestoring = !conversationID.isEmpty && ((restoreOffsetProvider?(conversationID) ?? 0) > 0.5)
        self._anchorToBottom = State(initialValue: !startsRestoring)
        #if !os(macOS)
        self._box = State(initialValue: ScrollStateBox(isActive: isActive, dynamicActiveCheck: isActiveCheck))
        self._anchorSizeChangesToBottom = State(initialValue: !startsRestoring)
        #endif
    }

    private var currentlyActive: Bool {
        isActive && (isActiveCheck?() ?? true)
    }

    private func syncJumpButtonState(now: Date = Date()) {
        let next = box.policy.showsJumpToLatestButton
        if jumpState.isVisible != next {
            jumpState.isVisible = next
        }
        #if os(macOS)
        if !box.policy.followsLatest && anchorToBottom {
            anchorToBottom = false
        }
        #else
        if !box.policy.followsLatest && anchorToBottom {
            anchorToBottom = false
        } else if box.policy.followsLatest && !anchorToBottom {
            anchorToBottom = true
        }
        let nextSizeAnchor = box.policy.shouldAnchorSizeChangesToBottom(now: now, reduceMotion: reduceMotion)
        if anchorSizeChangesToBottom != nextSizeAnchor {
            anchorSizeChangesToBottom = nextSizeAnchor
        }
        #endif
    }

    private func setReportedLiveScrolling(_ scrolling: Bool) {
        guard box.reportedLiveScrolling != scrolling else { return }
        box.reportedLiveScrolling = scrolling
        onLiveScrollChange?(scrolling)
    }

    #if os(macOS)
    private static func readMacMetrics(from scrollView: NSScrollView) -> ConversationScrollPolicy.Metrics? {
        guard let doc = scrollView.documentView else { return nil }
        let clip = scrollView.contentView
        let insets = scrollView.contentInsets
        let contentHeight = quantize(doc.bounds.height)
        let topInset = quantize(insets.top)
        let bottomInset = quantize(insets.bottom)
        let visibleHeight = quantize(max(0, clip.bounds.height - insets.top - insets.bottom))
        let offset = quantize(clip.bounds.origin.y)
        let distanceFromBottom = quantize(contentHeight - (offset + topInset + visibleHeight))
        return ConversationScrollPolicy.Metrics(
            contentHeight: contentHeight,
            containerHeight: visibleHeight,
            topInset: topInset,
            bottomInset: bottomInset,
            offset: offset,
            distanceFromBottom: distanceFromBottom
        )
    }

    private static func macBottomOffset(for scrollView: NSScrollView) -> CGFloat? {
        guard let doc = scrollView.documentView else { return nil }
        let clip = scrollView.contentView
        let insets = scrollView.contentInsets
        let minY = -insets.top
        return max(minY, doc.bounds.height - clip.bounds.height + insets.bottom)
    }

    private static func macTopOffset(for scrollView: NSScrollView) -> CGFloat? {
        guard scrollView.documentView != nil else { return nil }
        return -scrollView.contentInsets.top
    }

    @discardableResult
    private func applyMacRestoredOffsetY(_ savedOffsetY: CGFloat) -> Bool {
        guard let scrollView = box.attachedScrollView, let doc = scrollView.documentView else { return false }
        let clip = scrollView.contentView
        let insets = scrollView.contentInsets
        let minY = -insets.top
        let maxY = max(minY, doc.bounds.height - clip.bounds.height + insets.bottom)
        let targetY = min(maxY, max(minY, savedOffsetY - insets.top))
        box.isProgrammaticJump = true
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: targetY))
        scrollView.reflectScrolledClipView(clip)
        box.isProgrammaticJump = false
        if let settled = Self.readMacMetrics(from: scrollView) {
            box.lastActiveMetrics = settled
        }
        return true
    }

    private func performMacEdgeScroll(_ edge: MorphMacConversationScrollRegistry.Edge) -> Bool {
        guard currentlyActive, let scrollView = box.attachedScrollView else { return false }
        box.cancelSettleTask()
        if let fresh = Self.readMacMetrics(from: scrollView) {
            let prev = box.lastActiveMetrics ?? fresh
            box.lastActiveMetrics = fresh
            _ = box.policy.geometryChanged(
                from: prev,
                to: fresh,
                now: Date(),
                isUserInteracting: false,
                isProgrammaticAnimating: box.isProgrammaticAnimating,
                reduceMotion: reduceMotion
            )
        }
        let command: ConversationScrollPolicy.Command
        switch edge {
        case .top:
            command = box.policy.jumpToTopRequested(now: Date(), reduceMotion: reduceMotion)
        case .bottom:
            command = box.policy.jumpToLatestTapped(reduceMotion: reduceMotion)
        }
        syncJumpButtonState()
        executeMac(command, duration: 0.22)
        return true
    }

    private func executeMac(_ command: ConversationScrollPolicy.Command, duration: CFTimeInterval = 0.28) {
        guard command != .none,
              let scrollView = box.attachedScrollView else {
            return
        }
        let targetY: CGFloat?
        let animated: Bool
        switch command {
        case .none:
            return
        case .jumpToBottom:
            targetY = Self.macBottomOffset(for: scrollView)
            animated = false
        case .animateToBottom:
            targetY = Self.macBottomOffset(for: scrollView)
            animated = true
        case .jumpToTop:
            targetY = Self.macTopOffset(for: scrollView)
            animated = false
        case .animateToTop:
            targetY = Self.macTopOffset(for: scrollView)
            animated = true
        }
        guard let resolvedY = targetY else { return }
        let clip = scrollView.contentView
        let target = NSPoint(x: clip.bounds.origin.x, y: resolvedY)

        if !animated || abs(clip.bounds.origin.y - resolvedY) <= 0.5 {
            box.animationGeneration &+= 1
            box.isProgrammaticAnimating = false
            box.isProgrammaticJump = true
            clip.scroll(to: target)
            scrollView.reflectScrolledClipView(clip)
            box.isProgrammaticJump = false
            if let settled = Self.readMacMetrics(from: scrollView) {
                box.lastActiveMetrics = settled
                _ = box.policy.geometryChanged(
                    from: settled,
                    to: settled,
                    now: Date(),
                    isUserInteracting: false,
                    isProgrammaticAnimating: false,
                    reduceMotion: reduceMotion
                )
                syncJumpButtonState()
            }
            return
        }

        box.animationGeneration &+= 1
        let generation = box.animationGeneration
        box.isProgrammaticAnimating = true
        let stateBox = box
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            clip.animator().setBoundsOrigin(target)
        }, completionHandler: { [weak stateBox, weak scrollView] in
            Task { @MainActor in
                guard let stateBox, stateBox.animationGeneration == generation else { return }
                stateBox.isProgrammaticAnimating = false
                if let scrollView {
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                    if let settled = Self.readMacMetrics(from: scrollView) {
                        let prev = stateBox.lastActiveMetrics ?? settled
                        stateBox.lastActiveMetrics = settled
                        var followUp = stateBox.policy.geometryChanged(
                            from: prev,
                            to: settled,
                            now: Date(),
                            isUserInteracting: stateBox.isUserInteracting,
                            isProgrammaticAnimating: false,
                            reduceMotion: reduceMotion
                        )
                        if followUp == .none {
                            followUp = stateBox.policy.settleIfNeeded(
                                now: Date(),
                                isUserInteracting: stateBox.isUserInteracting,
                                isProgrammaticAnimating: false,
                                reduceMotion: reduceMotion
                            )
                        }
                        syncJumpButtonState()
                        if followUp != .none {
                            executeMac(followUp)
                        }
                    }
                }
            }
        })
    }
    #endif

    private func execute(_ command: ConversationScrollPolicy.Command, animation: Animation = AnymorphMotion.submit) {
        #if os(macOS)
        executeMac(command)
        #else
        switch command {
        case .none:
            return
        case .jumpToBottom:
            if let scrollView = box.attachedScrollView,
               scrollView.window != nil,
               scrollView.bounds.height > 0.5 {
                Self.pinIOSBottomWithoutAnimation(scrollView)
            } else {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    position.scrollTo(edge: .bottom)
                }
            }
        case .animateToBottom:
            withAnimation(animation) {
                position.scrollTo(edge: .bottom)
            }
        case .jumpToTop:
            if let scrollView = box.attachedScrollView {
                let topY = -scrollView.adjustedContentInset.top
                if abs(scrollView.contentOffset.y - topY) > 0.5 {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: topY), animated: false)
                    CATransaction.commit()
                }
            } else {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    position.scrollTo(edge: .top)
                }
            }
        case .animateToTop:
            withAnimation(animation) {
                position.scrollTo(edge: .top)
            }
        }
        #endif
    }

    private func reportScrollStateIfSettled(for targetID: String, metrics: ConversationScrollPolicy.Metrics) {
        guard !targetID.isEmpty,
              !box.isRestoringOffset,
              let onScrollStateChange else { return }
        let follows = box.policy.followsLatest
        // Never overwrite a pinned room's saved state with an intermediate pre-bottom layout frame.
        if follows && metrics.distanceFromBottom > ConversationScrollPolicy.bottomTolerance {
            return
        }
        onScrollStateChange(targetID, follows, max(0, CGFloat(metrics.visibleTop)))
    }

    /// Debounces non-live-scroll persistence (discrete wheel ticks / programmatic jumps) so 120Hz scroll frames
    /// never churn scroll-state LRU caches.
    private func scheduleDebouncedPersist(for targetID: String) {
        guard !targetID.isEmpty, !box.isRestoringOffset, onScrollStateChange != nil else { return }
        box.cancelPersistTask()
        let stateBox = box
        box.persistTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, !stateBox.isUserInteracting, !stateBox.isRestoringOffset else { return }
            stateBox.persistTask = nil
            if let last = stateBox.lastActiveMetrics {
                reportScrollStateIfSettled(for: targetID, metrics: last)
            }
        }
    }

    private func snapshotCurrentConversationState(for targetID: String) {
        box.cancelPersistTask()
        guard !targetID.isEmpty, !box.isRestoringOffset, let onScrollStateChange else { return }
        #if os(macOS)
        if let scrollView = box.attachedScrollView,
           let fresh = Self.readMacMetrics(from: scrollView) {
            let offsetY = max(0, CGFloat(fresh.visibleTop))
            let pinned = box.policy.followsLatest || fresh.distanceFromBottom <= ConversationScrollPolicy.bottomTolerance
            onScrollStateChange(targetID, pinned, offsetY)
            return
        }
        #else
        if let scrollView = box.attachedScrollView,
           scrollView.bounds.height > 0.5 {
            let fresh = Self.readIOSMetrics(from: scrollView)
            let offsetY = max(0, CGFloat(fresh.visibleTop))
            let pinned = box.policy.followsLatest || fresh.distanceFromBottom <= ConversationScrollPolicy.bottomTolerance
            onScrollStateChange(targetID, pinned, offsetY)
            return
        }
        #endif
        if let last = box.lastActiveMetrics {
            let offsetY = max(0, CGFloat(last.visibleTop))
            let pinned = box.policy.followsLatest || last.distanceFromBottom <= ConversationScrollPolicy.bottomTolerance
            onScrollStateChange(targetID, pinned, offsetY)
        }
    }

    private func applyConversationEntry(for targetID: String) {
        box.cancelRestoreTask()
        box.lastActiveMetrics = nil
        if let savedOffsetY = restoreOffsetProvider?(targetID), savedOffsetY > 0.5 {
            box.cancelSettleTask()
            anchorToBottom = false
            #if !os(macOS)
            anchorSizeChangesToBottom = false
            #endif
            box.policy.pauseFollowForAnchor(now: Date())
            syncJumpButtonState()
            box.isRestoringOffset = true
            box.restoreTask = Task { @MainActor in
                let delaysMs: [UInt64] = [0, 40, 120]
                for delay in delaysMs {
                    if delay == 0 {
                        await Task.yield()
                    } else {
                        try? await Task.sleep(for: .milliseconds(delay))
                    }
                    guard !Task.isCancelled, currentlyActive else { return }
                    #if os(macOS)
                    _ = applyMacRestoredOffsetY(savedOffsetY)
                    #else
                    if let scrollView = box.attachedScrollView {
                        let insets = scrollView.adjustedContentInset
                        let minY = -insets.top
                        let maxY = max(minY, scrollView.contentSize.height - scrollView.bounds.height + insets.bottom)
                        let targetY = min(maxY, max(minY, savedOffsetY - insets.top))
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: targetY), animated: false)
                        CATransaction.commit()
                    } else {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) {
                            position.scrollTo(y: savedOffsetY)
                        }
                    }
                    #endif
                }
                box.isRestoringOffset = false
            }
            return
        }

        anchorToBottom = true
        #if !os(macOS)
        anchorSizeChangesToBottom = true
        #endif
        let command = box.policy.conversationChanged(now: Date())
        syncJumpButtonState()
        execute(command)
        scheduleSettleCheck(includeTransitionPass: true)
    }

    /// Re-verifies that the viewport actually reached the bottom after SwiftUI commits multi-pass layout
    /// (safe-area insets, Markdown tables, WebKit email heights, async message hydration, or an iOS `NavigationStack` push transition).
    /// No-ops immediately if already at the bottom or if the member interacted / scrolled up.
    private func scheduleSettleCheck(includeTransitionPass: Bool) {
        let now = Date()
        if includeTransitionPass {
            box.transitionSettleDeadline = max(box.transitionSettleDeadline, now.addingTimeInterval(0.95))
        }
        let runTransitionPass = includeTransitionPass || now < box.transitionSettleDeadline
        box.cancelSettleTask()
        box.settleTask = Task { @MainActor in
            let delaysMs: [UInt64] = runTransitionPass ? [0, 60, 180, 420, 850] : [0, 80]
            for delay in delaysMs {
                if delay == 0 {
                    await Task.yield()
                } else {
                    try? await Task.sleep(for: .milliseconds(delay))
                }
                guard !Task.isCancelled, currentlyActive, !box.isRestoringOffset else { return }
                #if os(macOS)
                if let scrollView = box.attachedScrollView,
                   let fresh = Self.readMacMetrics(from: scrollView) {
                    let prev = box.lastActiveMetrics ?? fresh
                    box.lastActiveMetrics = fresh
                    let geoCmd = box.policy.geometryChanged(
                        from: prev,
                        to: fresh,
                        now: Date(),
                        isUserInteracting: box.isUserInteracting,
                        isProgrammaticAnimating: box.isProgrammaticAnimating,
                        reduceMotion: reduceMotion
                    )
                    syncJumpButtonState()
                    if geoCmd != .none {
                        execute(geoCmd)
                        continue
                    }
                }
                let isAnimating = box.isProgrammaticAnimating
                #else
                if let scrollView = box.attachedScrollView,
                   scrollView.window != nil,
                   scrollView.bounds.height > 0.5 {
                    let fresh = Self.readIOSMetrics(from: scrollView)
                    let prev = box.lastActiveMetrics ?? fresh
                    box.lastActiveMetrics = fresh
                    let geoCmd = box.policy.geometryChanged(
                        from: prev,
                        to: fresh,
                        now: Date(),
                        isUserInteracting: box.isUserInteracting,
                        isProgrammaticAnimating: box.scrollPhase == .animating,
                        reduceMotion: reduceMotion
                    )
                    syncJumpButtonState()
                    if geoCmd != .none {
                        execute(geoCmd)
                        continue
                    }
                }
                let isAnimating = box.scrollPhase == .animating
                #endif
                let command = box.policy.settleIfNeeded(
                    now: Date(),
                    isUserInteracting: box.isUserInteracting,
                    isProgrammaticAnimating: isAnimating,
                    reduceMotion: reduceMotion
                )
                syncJumpButtonState()
                if command != .none {
                    execute(command)
                } else if !box.policy.followsLatest || box.isUserInteracting {
                    return
                }
            }
        }
    }

    func body(content: Content) -> some View {
        #if os(macOS)
        content
            .defaultScrollAnchor(anchorToBottom ? .bottom : nil, for: .initialOffset)
            .background {
                MorphMacConversationScrollBridge(
                    box: box,
                    scope: scope,
                    isActiveCheck: { currentlyActive },
                    onMetricsChanged: { newMetrics in
                        guard currentlyActive else { return }
                        if box.isRestoringOffset {
                            box.lastActiveMetrics = newMetrics
                            return
                        }
                        let oldMetrics = box.lastActiveMetrics ?? newMetrics
                        box.lastActiveMetrics = newMetrics
                        let command = box.policy.geometryChanged(
                            from: oldMetrics,
                            to: newMetrics,
                            now: Date(),
                            isUserInteracting: box.isUserInteracting,
                            isProgrammaticAnimating: box.isProgrammaticAnimating,
                            reduceMotion: reduceMotion
                        )
                        syncJumpButtonState()
                        execute(command)
                        if !box.isLiveScrolling {
                            scheduleDebouncedPersist(for: conversationID)
                        }
                    },
                    onLiveScrollStateChange: { scrolling in
                        if scrolling {
                            box.cancelPersistTask()
                            if currentlyActive {
                                setReportedLiveScrolling(true)
                            }
                        } else {
                            setReportedLiveScrolling(false)
                        }
                    },
                    onLiveScrollEnded: {
                        guard currentlyActive else { return }
                        box.cancelPersistTask()
                        if let scrollView = box.attachedScrollView,
                           let fresh = Self.readMacMetrics(from: scrollView) {
                            reportScrollStateIfSettled(for: conversationID, metrics: fresh)
                        }
                        guard box.policy.followsLatest else { return }
                        let command = box.policy.settleIfNeeded(
                            now: Date(),
                            isUserInteracting: false,
                            isProgrammaticAnimating: box.isProgrammaticAnimating,
                            reduceMotion: reduceMotion
                        )
                        syncJumpButtonState()
                        execute(command)
                    },
                    onEdgeScroll: { edge in
                        performMacEdgeScroll(edge)
                    }
                )
            }
            .onAppear {
                if currentlyActive {
                    applyConversationEntry(for: conversationID)
                }
            }
            .onDisappear {
                setReportedLiveScrolling(false)
                snapshotCurrentConversationState(for: conversationID)
                box.cancelSettleTask()
                box.cancelRestoreTask()
                box.cancelPersistTask()
            }
            .modifier(MorphMacConversationActivity(isActive: { currentlyActive }) { active in
                // Offscreen layout can clamp the offset before new progress is rendered. Don't
                // interpret the difference from a pre-switch offset as the member scrolling up.
                if !active {
                    setReportedLiveScrolling(false)
                    snapshotCurrentConversationState(for: conversationID)
                    box.lastActiveMetrics = nil
                }
                if active && box.policy.followsLatest {
                    scheduleSettleCheck(includeTransitionPass: true)
                } else {
                    box.cancelSettleTask()
                }
            })
            .onChange(of: conversationID) { oldID, newID in
                if !oldID.isEmpty, oldID != newID {
                    snapshotCurrentConversationState(for: oldID)
                }
                applyConversationEntry(for: newID)
            }
            .onChange(of: animatedScrollTrigger) { _, _ in
                let command = box.policy.submitTriggered(now: Date(), reduceMotion: reduceMotion)
                syncJumpButtonState()
                execute(command)
            }
            .onChange(of: isHistoryPrependInProgress) { _, inProgress in
                if inProgress {
                    box.cancelSettleTask()
                }
                box.policy.setHistoryPrependInProgress(inProgress, now: Date())
                syncJumpButtonState()
            }
            .onChange(of: pauseFollowTrigger) { _, _ in
                box.cancelSettleTask()
                box.policy.pauseFollowForAnchor(now: Date())
                syncJumpButtonState()
            }
            .overlay(alignment: .bottom) {
                jumpToLatestOverlay
            }
        #else
        content
            .environment(\.morphIOSConversationScrollAnchorTarget, MorphIOSConversationScrollAnchorTarget(box: box))
            .scrollPosition($position)
            .defaultScrollAnchor(anchorToBottom ? .bottom : nil, for: .initialOffset)
            .defaultScrollAnchor(anchorSizeChangesToBottom ? .bottom : nil, for: .sizeChanges)
            .onChange(of: reduceMotion, initial: true) { _, next in
                box.reduceMotionFlag = next
            }
            .onScrollPhaseChange { oldPhase, newPhase in
                box.scrollPhase = newPhase
                let isInteracting = newPhase == .tracking || newPhase == .interacting || newPhase == .decelerating
                if isInteracting {
                    box.cancelPersistTask()
                    if currentlyActive {
                        setReportedLiveScrolling(true)
                    }
                } else {
                    setReportedLiveScrolling(false)
                }
                if newPhase == .tracking || newPhase == .interacting {
                    box.cancelSettleTask()
                    box.cancelRestoreTask()
                } else if newPhase == .idle,
                          (oldPhase == .tracking || oldPhase == .interacting || oldPhase == .decelerating || oldPhase == .animating),
                          currentlyActive {
                    if let last = box.lastActiveMetrics {
                        reportScrollStateIfSettled(for: conversationID, metrics: last)
                    }
                    if box.policy.followsLatest, oldPhase != .animating {
                        scheduleSettleCheck(includeTransitionPass: false)
                    }
                }
            }
            .onAppear {
                box.isActiveFlag = isActive
                box.dynamicActiveCheck = isActiveCheck
                box.reduceMotionFlag = reduceMotion
                if currentlyActive {
                    applyConversationEntry(for: conversationID)
                }
            }
            .onDisappear {
                setReportedLiveScrolling(false)
                snapshotCurrentConversationState(for: conversationID)
                box.cancelSettleTask()
                box.cancelRestoreTask()
                box.cancelPersistTask()
            }
            .onChange(of: isActive) { _, active in
                box.isActiveFlag = active
                box.dynamicActiveCheck = isActiveCheck
                if active {
                    box.attachedObserver?.invalidateObservedLayout()
                    if box.policy.followsLatest {
                        if let scrollView = box.attachedScrollView,
                           scrollView.window != nil,
                           scrollView.bounds.height > 0.5,
                           !box.isRestoringOffset,
                           !box.isUserInteracting,
                           box.shouldAnchorSizeChangesToBottom() {
                            Self.pinIOSBottomWithoutAnimation(scrollView)
                        }
                        scheduleSettleCheck(includeTransitionPass: true)
                    }
                } else {
                    setReportedLiveScrolling(false)
                    snapshotCurrentConversationState(for: conversationID)
                    box.lastActiveMetrics = nil
                    box.attachedObserver?.invalidateObservedLayout()
                    box.cancelSettleTask()
                }
            }
            .onChange(of: conversationID) { oldID, newID in
                if !oldID.isEmpty, oldID != newID {
                    snapshotCurrentConversationState(for: oldID)
                }
                applyConversationEntry(for: newID)
            }
            .onChange(of: animatedScrollTrigger) { _, _ in
                let command = box.policy.submitTriggered(now: Date(), reduceMotion: reduceMotion)
                syncJumpButtonState()
                execute(command)
            }
            .onChange(of: isHistoryPrependInProgress) { _, inProgress in
                if inProgress {
                    box.cancelSettleTask()
                }
                box.policy.setHistoryPrependInProgress(inProgress, now: Date())
                syncJumpButtonState()
            }
            .onChange(of: pauseFollowTrigger) { _, _ in
                box.cancelSettleTask()
                box.policy.pauseFollowForAnchor(now: Date())
                syncJumpButtonState()
            }
            .onScrollGeometryChange(for: GeometrySnapshot.self) { geometry in
                // Keep this transform strictly dependent on `isActive` and `geometry` — never call
                // `isActiveCheck?()` here because SwiftUI tracks `@Observable` reads inside the transform,
                // which would subscribe every warm background ScrollView to `selectedCodeThreadId`.
                guard isActive else { return .inactive }
                return .active(
                    ConversationScrollPolicy.Metrics(
                        contentHeight: Self.quantize(geometry.contentSize.height),
                        containerHeight: Self.quantize(geometry.containerSize.height),
                        topInset: Self.quantize(geometry.contentInsets.top),
                        bottomInset: Self.quantize(geometry.contentInsets.bottom),
                        offset: Self.quantize(geometry.contentOffset.y),
                        // How far the content runs on below what the member sees. The container size leaves out the
                        // insets (the composer, the safe area) and the offset counts from minus the top inset, so the
                        // part the insets leave uncovered ends at offset + top inset + container height. Less than zero
                        // while the view is pulled past the bottom.
                        distanceFromBottom: Self.quantize(
                            geometry.contentSize.height
                                - (geometry.contentOffset.y + geometry.contentInsets.top + geometry.containerSize.height)
                        )
                    )
                )
            } action: { oldSnapshot, newSnapshot in
                guard currentlyActive, case .active(let newMetrics) = newSnapshot else { return }
                if box.isRestoringOffset {
                    box.lastActiveMetrics = newMetrics
                    return
                }
                let oldMetrics: ConversationScrollPolicy.Metrics
                if case .active(let prev) = oldSnapshot {
                    oldMetrics = prev
                } else {
                    oldMetrics = box.lastActiveMetrics ?? newMetrics
                }
                box.lastActiveMetrics = newMetrics
                let command = box.policy.geometryChanged(
                    from: oldMetrics,
                    to: newMetrics,
                    now: Date(),
                    isUserInteracting: box.isUserInteracting,
                    isProgrammaticAnimating: box.scrollPhase == .animating,
                    reduceMotion: reduceMotion
                )
                syncJumpButtonState()
                execute(command)
                if !box.isUserInteracting {
                    scheduleDebouncedPersist(for: conversationID)
                }
            }
            .overlay(alignment: .bottom) {
                jumpToLatestOverlay
            }
        #endif
    }

    private var jumpToLatestOverlay: some View {
        MorphJumpToLatestOverlay(state: jumpState) {
            let command = box.policy.jumpToLatestTapped(reduceMotion: reduceMotion)
            syncJumpButtonState()
            execute(command, animation: AnymorphMotion.base)
        }
    }
}

/// Isolated leaf button so toggling jump-to-latest visibility mid-scroll never invalidates
/// `MorphConversationScroll.body` or calls `updateNSView` on the scroll bridge.
private struct MorphJumpToLatestOverlay: View {
    let state: MorphConversationScroll.JumpToLatestState
    let onTap: () -> Void

    var body: some View {
        let isVisible = state.isVisible
        Group {
            if isVisible {
                Button(action: onTap) {
                    Image(systemName: "arrow.down")
                }
                .morphRound(diameter: 36, .floating)
                .padding(.bottom, 12)
                .transition(.opacity)
                .help(L("Jump to latest message"))
                .accessibilityLabel(L("Jump to latest message"))
            }
        }
        .animation(AnymorphMotion.fast, value: isVisible)
    }
}

#if os(macOS)
/// Warm Code panes stay mounted with `isActive == true`. Observe the dynamic selection here,
/// not in the conversation body, so switching threads doesn't rebuild the message tree.
private struct MorphMacConversationActivity: ViewModifier {
    let isActive: () -> Bool
    let onChange: (Bool) -> Void

    func body(content: Content) -> some View {
        content.onChange(of: isActive()) { _, active in onChange(active) }
    }
}

/// Observes the macOS `NSScrollView` backing a conversation `ScrollView` directly through AppKit notifications
/// instead of SwiftUI `.onScrollGeometryChange` / `.scrollPosition`, keeping SwiftUI's `AttributeGraph` completely
/// idle during trackpad scrolling and tuning `verticalLineScroll` for smooth mouse-wheel steps.
private struct MorphMacConversationScrollBridge: NSViewRepresentable {
    let box: MorphConversationScroll.ScrollStateBox
    let scope: MorphConversationScrollScope
    let isActiveCheck: () -> Bool
    let onMetricsChanged: (ConversationScrollPolicy.Metrics) -> Void
    let onLiveScrollStateChange: (Bool) -> Void
    let onLiveScrollEnded: () -> Void
    let onEdgeScroll: (MorphMacConversationScrollRegistry.Edge) -> Bool

    func makeNSView(context: Context) -> MorphMacConversationScrollObserverView {
        let view = MorphMacConversationScrollObserverView()
        view.configure(
            box: box,
            scope: scope,
            isActiveCheck: isActiveCheck,
            onMetricsChanged: onMetricsChanged,
            onLiveScrollStateChange: onLiveScrollStateChange,
            onLiveScrollEnded: onLiveScrollEnded,
            onEdgeScroll: onEdgeScroll
        )
        return view
    }

    func updateNSView(_ view: MorphMacConversationScrollObserverView, context: Context) {
        view.configure(
            box: box,
            scope: scope,
            isActiveCheck: isActiveCheck,
            onMetricsChanged: onMetricsChanged,
            onLiveScrollStateChange: onLiveScrollStateChange,
            onLiveScrollEnded: onLiveScrollEnded,
            onEdgeScroll: onEdgeScroll
        )
        view.attachIfNeeded()
    }

    static func dismantleNSView(_ view: MorphMacConversationScrollObserverView, coordinator: ()) {
        view.detach()
    }
}

@MainActor
private final class MorphMacConversationScrollObserverView: NSView {
    private weak var box: MorphConversationScroll.ScrollStateBox?
    private var scope: MorphConversationScrollScope = .other
    private var isActiveCheck: (() -> Bool)?
    private var onMetricsChanged: ((ConversationScrollPolicy.Metrics) -> Void)?
    private var onLiveScrollStateChange: ((Bool) -> Void)?
    private var onLiveScrollEnded: (() -> Void)?
    private var onEdgeScroll: ((MorphMacConversationScrollRegistry.Edge) -> Bool)?

    private weak var observedScrollView: NSScrollView?
    private weak var observedClipView: NSClipView?
    private weak var observedDocumentView: NSView?
    private var lastDeliveredMetrics: ConversationScrollPolicy.Metrics?
    private var hasVerifiedScrollView = false

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(
        box: MorphConversationScroll.ScrollStateBox,
        scope: MorphConversationScrollScope,
        isActiveCheck: @escaping () -> Bool,
        onMetricsChanged: @escaping (ConversationScrollPolicy.Metrics) -> Void,
        onLiveScrollStateChange: @escaping (Bool) -> Void,
        onLiveScrollEnded: @escaping () -> Void,
        onEdgeScroll: @escaping (MorphMacConversationScrollRegistry.Edge) -> Bool
    ) {
        self.box = box
        self.scope = scope
        self.isActiveCheck = isActiveCheck
        self.onMetricsChanged = onMetricsChanged
        self.onLiveScrollStateChange = onLiveScrollStateChange
        self.onLiveScrollEnded = onLiveScrollEnded
        self.onEdgeScroll = onEdgeScroll
        if let sv = observedScrollView, sv.window != nil {
            registerScrollView(sv)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hasVerifiedScrollView = false
        if window == nil {
            detach()
        } else {
            attachIfNeeded()
            DispatchQueue.main.async { [weak self] in
                self?.attachIfNeeded()
            }
        }
    }

    override func layout() {
        super.layout()
        attachIfNeeded()
    }

    func attachIfNeeded() {
        guard window != nil else { return }
        if let sv = observedScrollView, sv.window === window {
            if hasVerifiedScrollView {
                if observedDocumentView !== sv.documentView {
                    observeDocumentView(sv.documentView)
                }
                return
            }
            // Verify once that the attached NSScrollView overlaps our non-zero bounds so an initial pass
            // can never stay locked onto an unrelated sibling NSScrollView.
            if bounds.width > 1, bounds.height > 1, let root = scrollSearchRoot() {
                let selfRect = convert(bounds, to: root)
                let svRect = sv.convert(sv.bounds, to: root)
                let inter = selfRect.intersection(svRect)
                if !inter.isNull && inter.width > 1 && inter.height > 1 {
                    hasVerifiedScrollView = true
                    if observedDocumentView !== sv.documentView {
                        observeDocumentView(sv.documentView)
                    }
                    return
                }
            } else {
                if observedDocumentView !== sv.documentView {
                    observeDocumentView(sv.documentView)
                }
                return
            }
        }
        guard let target = findMatchingScrollView() else { return }
        detach()
        observedScrollView = target
        hasVerifiedScrollView = bounds.width > 1 && bounds.height > 1
        box?.attachedScrollView = target
        MorphMacLiveScrollCoordinator.observe(scrollView: target)
        // Default AppKit NSScrollView lineScroll is 10pt (~0.4 lines); raise to ~1.5 lines for natural wheel speed.
        if target.verticalLineScroll < 30 {
            target.verticalLineScroll = 36
        }
        let clip = target.contentView
        observedClipView = clip
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(handleScrollGeometryNotification(_:)), name: NSView.boundsDidChangeNotification, object: clip)
        center.addObserver(self, selector: #selector(handleScrollGeometryNotification(_:)), name: NSView.frameDidChangeNotification, object: clip)
        center.addObserver(self, selector: #selector(handleWillStartLiveScroll(_:)), name: NSScrollView.willStartLiveScrollNotification, object: target)
        center.addObserver(self, selector: #selector(handleDidEndLiveScroll(_:)), name: NSScrollView.didEndLiveScrollNotification, object: target)
        registerScrollView(target)
        observeDocumentView(target.documentView)
        deliverCurrentMetrics()
    }

    private func registerScrollView(_ scrollView: NSScrollView) {
        guard scope.isCodeConversation, let isActiveCheck, let onEdgeScroll else {
            MorphMacConversationScrollRegistry.shared.unregister(id: ObjectIdentifier(self))
            return
        }
        MorphMacConversationScrollRegistry.shared.register(
            id: ObjectIdentifier(self),
            scope: scope,
            scrollView: scrollView,
            isActiveCheck: isActiveCheck,
            perform: onEdgeScroll
        )
    }

    private func observeDocumentView(_ doc: NSView?) {
        let center = NotificationCenter.default
        if let prev = observedDocumentView {
            center.removeObserver(self, name: NSView.frameDidChangeNotification, object: prev)
        }
        observedDocumentView = doc
        if let doc {
            doc.postsFrameChangedNotifications = true
            center.addObserver(self, selector: #selector(handleScrollGeometryNotification(_:)), name: NSView.frameDidChangeNotification, object: doc)
        }
    }

    func detach() {
        if box?.isLiveScrolling == true {
            box?.isLiveScrolling = false
            onLiveScrollStateChange?(false)
        }
        MorphMacConversationScrollRegistry.shared.unregister(id: ObjectIdentifier(self))
        NotificationCenter.default.removeObserver(self)
        if box?.attachedScrollView === observedScrollView {
            box?.attachedScrollView = nil
        }
        observedScrollView = nil
        observedClipView = nil
        observedDocumentView = nil
        lastDeliveredMetrics = nil
        hasVerifiedScrollView = false
    }

    private func scrollSearchRoot() -> NSView? {
        var root: NSView = self
        var depth = 0
        while let parent = root.superview, depth < 8 {
            root = parent
            depth += 1
            let className = NSStringFromClass(type(of: parent))
            if className.contains("NSHostingView") || className.contains("AppKitWindowHostingView") {
                break
            }
        }
        return root
    }

    private func findMatchingScrollView() -> NSScrollView? {
        guard bounds.width > 1, bounds.height > 1, let root = scrollSearchRoot() else { return nil }
        let selfRect = convert(bounds, to: root)
        var candidates: [NSScrollView] = []
        collectTopLevelScrollViews(in: root, into: &candidates)
        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 {
            return candidates[0]
        }
        // Match the NSScrollView whose frame overlaps this `.background` view best in `root` coordinates.
        var best: NSScrollView?
        var bestScore: CGFloat = -.greatestFiniteMagnitude
        for sv in candidates {
            let svRect = sv.convert(sv.bounds, to: root)
            let inter = selfRect.intersection(svRect)
            let overlap = inter.isNull ? 0 : (inter.width * inter.height)
            guard overlap > 0 else { continue }
            let sizePenalty = abs(svRect.width - selfRect.width) + abs(svRect.height - selfRect.height)
            let score = overlap - sizePenalty * 10
            if score > bestScore {
                bestScore = score
                best = sv
            }
        }
        return best
    }

    private func collectTopLevelScrollViews(in view: NSView, into out: inout [NSScrollView]) {
        if let sv = view as? NSScrollView {
            // Skip nested scroll views and tiny horizontal strips.
            if sv.enclosingScrollView == nil {
                out.append(sv)
            }
            return
        }
        for sub in view.subviews {
            collectTopLevelScrollViews(in: sub, into: &out)
        }
    }

    @objc private func handleWillStartLiveScroll(_ notification: Notification) {
        box?.isLiveScrolling = true
        box?.cancelSettleTask()
        box?.cancelRestoreTask()
        box?.cancelPersistTask()
        onLiveScrollStateChange?(true)
    }

    @objc private func handleDidEndLiveScroll(_ notification: Notification) {
        box?.isLiveScrolling = false
        onLiveScrollStateChange?(false)
        deliverCurrentMetrics()
        onLiveScrollEnded?()
    }

    @objc private func handleScrollGeometryNotification(_ notification: Notification) {
        guard let box, !box.isProgrammaticJump else { return }
        if let sv = observedScrollView, observedDocumentView !== sv.documentView {
            observeDocumentView(sv.documentView)
        }
        deliverCurrentMetrics()
    }

    private func deliverCurrentMetrics() {
        guard isActiveCheck?() ?? true,
              let scrollView = observedScrollView,
              let doc = scrollView.documentView else { return }
        let clip = scrollView.contentView
        let insets = scrollView.contentInsets
        let contentHeight = MorphConversationScroll.quantize(doc.bounds.height)
        let topInset = MorphConversationScroll.quantize(insets.top)
        let bottomInset = MorphConversationScroll.quantize(insets.bottom)
        let visibleHeight = MorphConversationScroll.quantize(max(0, clip.bounds.height - insets.top - insets.bottom))
        let offset = MorphConversationScroll.quantize(clip.bounds.origin.y)
        let distanceFromBottom = MorphConversationScroll.quantize(contentHeight - (offset + topInset + visibleHeight))
        let metrics = ConversationScrollPolicy.Metrics(
            contentHeight: contentHeight,
            containerHeight: visibleHeight,
            topInset: topInset,
            bottomInset: bottomInset,
            offset: offset,
            distanceFromBottom: distanceFromBottom
        )
        guard metrics != lastDeliveredMetrics else { return }
        lastDeliveredMetrics = metrics
        onMetricsChanged?(metrics)
    }
}
#else
extension MorphConversationScroll {
    fileprivate static func readIOSMetrics(from scrollView: UIScrollView) -> ConversationScrollPolicy.Metrics {
        let insets = scrollView.adjustedContentInset
        let contentHeight = quantize(scrollView.contentSize.height)
        let topInset = quantize(insets.top)
        let bottomInset = quantize(insets.bottom)
        let visibleHeight = quantize(max(0, scrollView.bounds.height - insets.top - insets.bottom))
        let offset = quantize(scrollView.contentOffset.y)
        let distanceFromBottom = quantize(contentHeight - (offset + topInset + visibleHeight))
        return ConversationScrollPolicy.Metrics(
            contentHeight: contentHeight,
            containerHeight: visibleHeight,
            topInset: topInset,
            bottomInset: bottomInset,
            offset: offset,
            distanceFromBottom: distanceFromBottom
        )
    }

    fileprivate static func pinIOSBottomWithoutAnimation(_ scrollView: UIScrollView) {
        guard scrollView.bounds.height > 0.5 else { return }
        let insets = scrollView.adjustedContentInset
        let minY = -insets.top
        let bottomY = max(minY, scrollView.contentSize.height - scrollView.bounds.height + insets.bottom)
        guard bottomY - scrollView.contentOffset.y > 0.5 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: bottomY), animated: false)
        CATransaction.commit()
    }
}

/// Stable reference wrapper passed from `MorphConversationScroll` into its `ScrollView` content so a zero-size
/// anchor inside the scroll view binds directly to its own enclosing `UIScrollView`.
@MainActor
private struct MorphIOSConversationScrollAnchorTarget: Equatable {
    weak var box: MorphConversationScroll.ScrollStateBox?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.box === rhs.box
    }
}

private extension EnvironmentValues {
    @Entry var morphIOSConversationScrollAnchorTarget: MorphIOSConversationScrollAnchorTarget? = nil
}

/// Zero-size UIKit anchor placed inside a conversation `ScrollView`'s content so `MorphConversationScroll`
/// binds deterministically to its enclosing `UIScrollView` even when multiple warm panes share identical
/// bounds in the same `_UIHostingView` `ZStack` (e.g. unfolded iPhone Duo / iPad split layout).
private struct MorphIOSConversationScrollAnchorBridge: UIViewRepresentable {
    @Environment(\.morphIOSConversationScrollAnchorTarget) private var target

    func makeUIView(context: Context) -> MorphIOSConversationScrollObserverView {
        let view = MorphIOSConversationScrollObserverView()
        view.configure(box: target?.box)
        return view
    }

    func updateUIView(_ view: MorphIOSConversationScrollObserverView, context: Context) {
        view.configure(box: target?.box)
        view.attachIfNeeded()
    }

    static func dismantleUIView(_ view: MorphIOSConversationScrollObserverView, coordinator: ()) {
        view.detach()
    }
}

/// Synchronously pins the enclosing `UIScrollView` to the bottom inside UIKit's own layout/inset pass
/// whenever `adjustedContentInset`, `contentSize`, or `bounds.size` changes while bottom-following is active.
@MainActor
fileprivate final class MorphIOSConversationScrollObserverView: UIView {
    private struct ObservedLayout {
        let boundsSize: CGSize
        let contentSize: CGSize
        let insets: UIEdgeInsets

        func matches(_ other: ObservedLayout) -> Bool {
            abs(boundsSize.width - other.boundsSize.width) <= 0.5
                && abs(boundsSize.height - other.boundsSize.height) <= 0.5
                && abs(contentSize.width - other.contentSize.width) <= 0.5
                && abs(contentSize.height - other.contentSize.height) <= 0.5
                && abs(insets.top - other.insets.top) <= 0.5
                && abs(insets.bottom - other.insets.bottom) <= 0.5
                && abs(insets.left - other.insets.left) <= 0.5
                && abs(insets.right - other.insets.right) <= 0.5
        }
    }

    private weak var box: MorphConversationScroll.ScrollStateBox?
    private weak var observedScrollView: UIScrollView?
    private var lastObservedLayout: ObservedLayout?
    private var kvoTokens: [NSKeyValueObservation] = []

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }

    func configure(box: MorphConversationScroll.ScrollStateBox?) {
        if self.box !== box {
            detach()
            self.box = box
        }
    }

    func invalidateObservedLayout() {
        lastObservedLayout = nil
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        if superview == nil {
            detach()
        } else {
            attachIfNeeded()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            detach()
        } else {
            attachIfNeeded()
            if observedScrollView == nil {
                DispatchQueue.main.async { [weak self] in
                    self?.attachIfNeeded()
                }
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        attachIfNeeded()
        if let scrollView = observedScrollView {
            handleLayoutObservation(for: scrollView)
        }
    }

    func attachIfNeeded() {
        guard let box, let win = window else { return }
        if let sv = observedScrollView, sv.window === win, isDescendant(of: sv) {
            return
        }
        guard let target = findEnclosingScrollView() else { return }
        detach()
        observedScrollView = target
        box.attachedScrollView = target
        box.attachedObserver = self
        lastObservedLayout = nil

        let insetObs = target.observe(\.adjustedContentInset, options: [.new]) { [weak self] sv, _ in
            MainActor.assumeIsolated {
                self?.handleLayoutObservation(for: sv)
            }
        }
        let sizeObs = target.observe(\.contentSize, options: [.new]) { [weak self] sv, _ in
            MainActor.assumeIsolated {
                self?.handleLayoutObservation(for: sv)
            }
        }
        let boundsObs = target.observe(\.bounds, options: [.new]) { [weak self] sv, _ in
            MainActor.assumeIsolated {
                self?.handleLayoutObservation(for: sv)
            }
        }
        kvoTokens = [insetObs, sizeObs, boundsObs]
        handleLayoutObservation(for: target)
    }

    func detach() {
        kvoTokens.forEach { $0.invalidate() }
        kvoTokens.removeAll()
        if let sv = observedScrollView, box?.attachedScrollView === sv {
            box?.attachedScrollView = nil
        }
        if box?.attachedObserver === self {
            box?.attachedObserver = nil
        }
        observedScrollView = nil
        lastObservedLayout = nil
    }

    private func handleLayoutObservation(for scrollView: UIScrollView) {
        let current = ObservedLayout(
            boundsSize: scrollView.bounds.size,
            contentSize: scrollView.contentSize,
            insets: scrollView.adjustedContentInset
        )
        if let prev = lastObservedLayout, prev.matches(current) {
            return
        }
        lastObservedLayout = current

        guard let box,
              box.isCurrentlyActive,
              !box.isRestoringOffset,
              box.scrollPhase != .animating,
              !scrollView.isTracking,
              !scrollView.isDragging,
              !scrollView.isDecelerating,
              box.shouldAnchorSizeChangesToBottom() else {
            return
        }
        MorphConversationScroll.pinIOSBottomWithoutAnimation(scrollView)
    }

    private func findEnclosingScrollView() -> UIScrollView? {
        var current: UIView? = superview
        while let ancestor = current {
            if let sv = ancestor as? UIScrollView, !(sv is UITextView) {
                return sv
            }
            current = ancestor.superview
        }
        return nil
    }
}
#endif

extension View {
    /// Places a zero-size anchor inside a conversation `ScrollView`'s content so iOS `MorphConversationScroll`
    /// binds directly to its own enclosing `UIScrollView` instead of guessing among sibling warm panes.
    func morphConversationScrollAnchor() -> some View {
        #if os(macOS)
        self
        #else
        background {
            MorphIOSConversationScrollAnchorBridge()
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        }
        #endif
    }

    /// See `MorphConversationScroll`. `conversationID` names what the scroll view shows, so opening another
    /// conversation lands on its latest message.
    func morphConversationScroll(
        _ position: Binding<ScrollPosition>,
        conversationID: String = "",
        animatedScrollTrigger: Int = 0,
        pauseFollowTrigger: Int = 0,
        isHistoryPrependInProgress: Bool = false,
        isActive: Bool = true,
        scope: MorphConversationScrollScope = .other,
        isActiveCheck: (() -> Bool)? = nil,
        restoreOffsetProvider: ((String) -> CGFloat?)? = nil,
        onScrollStateChange: ((String, Bool, CGFloat) -> Void)? = nil,
        onLiveScrollChange: ((Bool) -> Void)? = nil
    ) -> some View {
        modifier(MorphConversationScroll(
            position: position,
            conversationID: conversationID,
            animatedScrollTrigger: animatedScrollTrigger,
            pauseFollowTrigger: pauseFollowTrigger,
            isHistoryPrependInProgress: isHistoryPrependInProgress,
            isActive: isActive,
            scope: scope,
            isActiveCheck: isActiveCheck,
            restoreOffsetProvider: restoreOffsetProvider,
            onScrollStateChange: onScrollStateChange,
            onLiveScrollChange: onLiveScrollChange
        ))
    }
}
