import SwiftUI
import MorphCore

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
    /// Holds per-frame scroll metrics and phase outside SwiftUI `@State` so geometry ticks while scrolling never
    /// invalidate `MorphConversationScroll.body`; only transitions of `followsLatest` redraw the floating button.
    private final class ScrollStateBox {
        var policy = ConversationScrollPolicy()
        var scrollPhase: ScrollPhase = .idle
        var settleTask: Task<Void, Never>?
        var transitionSettleDeadline: Date = .distantPast
        var lastActiveMetrics: ConversationScrollPolicy.Metrics?

        var isUserInteracting: Bool {
            switch scrollPhase {
            case .tracking, .interacting, .decelerating:
                return true
            case .idle, .animating:
                return false
            }
        }

        func cancelSettleTask() {
            settleTask?.cancel()
            settleTask = nil
        }
    }

    private enum GeometrySnapshot: Equatable {
        case inactive
        case active(ConversationScrollPolicy.Metrics)
    }

    private static func quantize(_ value: CGFloat) -> Double {
        (Double(value) * 2.0).rounded() * 0.5
    }

    @Binding var position: ScrollPosition
    var conversationID: String
    var animatedScrollTrigger: Int = 0
    var pauseFollowTrigger: Int = 0
    var isHistoryPrependInProgress: Bool = false
    var isActive: Bool = true
    /// Optional dynamic active predicate used by macOS isolated `NSHostingView` warm panes so `body` does not
    /// observe `selectedCodeThreadId` while inactive scroll events are still ignored cleanly.
    var isActiveCheck: (() -> Bool)? = nil
    @State private var box = ScrollStateBox()
    @State private var showsJumpToLatest = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var currentlyActive: Bool {
        isActive && (isActiveCheck?() ?? true)
    }

    private func syncJumpButtonState() {
        let next = box.policy.showsJumpToLatestButton
        if showsJumpToLatest != next {
            showsJumpToLatest = next
        }
    }

    private func execute(_ command: ConversationScrollPolicy.Command, animation: Animation = AnymorphMotion.submit) {
        switch command {
        case .none:
            return
        case .jumpToBottom:
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                position.scrollTo(edge: .bottom)
            }
        case .animateToBottom:
            withAnimation(animation) {
                position.scrollTo(edge: .bottom)
            }
        case .jumpToTop:
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                position.scrollTo(edge: .top)
            }
        case .animateToTop:
            withAnimation(animation) {
                position.scrollTo(edge: .top)
            }
        }
    }

    /// Re-verifies that the viewport actually reached the bottom after SwiftUI commits multi-pass layout
    /// (safe-area insets, Markdown tables, async message hydration, or an iOS `NavigationStack` push transition).
    /// No-ops immediately if already at the bottom or if the member interacted / scrolled up.
    private func scheduleSettleCheck(includeTransitionPass: Bool) {
        let now = Date()
        if includeTransitionPass {
            box.transitionSettleDeadline = max(box.transitionSettleDeadline, now.addingTimeInterval(0.40))
        }
        let runTransitionPass = includeTransitionPass || now < box.transitionSettleDeadline
        box.cancelSettleTask()
        box.settleTask = Task { @MainActor in
            let delaysMs: [UInt64] = runTransitionPass ? [0, 80, 280] : [0, 80]
            for delay in delaysMs {
                if delay == 0 {
                    await Task.yield()
                } else {
                    try? await Task.sleep(for: .milliseconds(delay))
                }
                guard !Task.isCancelled else { return }
                let command = box.policy.settleIfNeeded(
                    now: Date(),
                    isUserInteracting: box.isUserInteracting,
                    isProgrammaticAnimating: box.scrollPhase == .animating,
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
        content
            .scrollPosition($position)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .onScrollPhaseChange { _, newPhase in
                box.scrollPhase = newPhase
                if newPhase == .tracking || newPhase == .interacting {
                    box.cancelSettleTask()
                }
            }
            .onAppear {
                if currentlyActive {
                    scheduleSettleCheck(includeTransitionPass: true)
                }
            }
            .onDisappear {
                box.cancelSettleTask()
            }
            .onChange(of: isActive) { _, active in
                if active {
                    if box.policy.followsLatest {
                        scheduleSettleCheck(includeTransitionPass: false)
                    }
                } else {
                    box.cancelSettleTask()
                }
            }
            .onChange(of: conversationID) { _, _ in
                box.lastActiveMetrics = nil
                let command = box.policy.conversationChanged()
                syncJumpButtonState()
                execute(command)
                scheduleSettleCheck(includeTransitionPass: true)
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
            }
            .overlay(alignment: .bottom) {
                Group {
                    if showsJumpToLatest {
                        Button {
                            let command = box.policy.jumpToLatestTapped(reduceMotion: reduceMotion)
                            syncJumpButtonState()
                            execute(command, animation: AnymorphMotion.base)
                        } label: {
                            Image(systemName: "arrow.down")
                        }
                        .morphRound(diameter: 36, .floating)
                        .padding(.bottom, 12)
                        .transition(.opacity)
                        .help(L("Jump to latest message"))
                        .accessibilityLabel(L("Jump to latest message"))
                    }
                }
                .animation(AnymorphMotion.fast, value: showsJumpToLatest)
            }
    }
}

extension View {
    /// See `MorphConversationScroll`. `conversationID` names what the scroll view shows, so opening another
    /// conversation lands on its latest message.
    func morphConversationScroll(
        _ position: Binding<ScrollPosition>,
        conversationID: String = "",
        animatedScrollTrigger: Int = 0,
        pauseFollowTrigger: Int = 0,
        isHistoryPrependInProgress: Bool = false,
        isActive: Bool = true,
        isActiveCheck: (() -> Bool)? = nil
    ) -> some View {
        modifier(MorphConversationScroll(
            position: position,
            conversationID: conversationID,
            animatedScrollTrigger: animatedScrollTrigger,
            pauseFollowTrigger: pauseFollowTrigger,
            isHistoryPrependInProgress: isHistoryPrependInProgress,
            isActive: isActive,
            isActiveCheck: isActiveCheck
        ))
    }
}
