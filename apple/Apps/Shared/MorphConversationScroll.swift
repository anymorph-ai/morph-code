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

        var isUserInteracting: Bool {
            switch scrollPhase {
            case .tracking, .interacting, .decelerating:
                return true
            case .idle, .animating:
                return false
            }
        }
    }

    @Binding var position: ScrollPosition
    var conversationID: String
    var animatedScrollTrigger: Int = 0
    @State private var box = ScrollStateBox()
    @State private var followsLatest = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func syncFollowsLatest() {
        let next = box.policy.followsLatest
        if followsLatest != next {
            followsLatest = next
        }
    }

    private func execute(_ command: ConversationScrollPolicy.Command, animation: Animation = AnymorphMotion.submit) {
        switch command {
        case .none:
            return
        case .jumpToBottom:
            position.scrollTo(edge: .bottom)
        case .animateToBottom:
            withAnimation(animation) {
                position.scrollTo(edge: .bottom)
            }
        }
    }

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .onScrollPhaseChange { _, newPhase in
                box.scrollPhase = newPhase
            }
            .onChange(of: conversationID) { _, _ in
                let command = box.policy.conversationChanged()
                syncFollowsLatest()
                execute(command)
            }
            .onChange(of: animatedScrollTrigger) { _, _ in
                let command = box.policy.submitTriggered(now: Date(), reduceMotion: reduceMotion)
                syncFollowsLatest()
                execute(command)
            }
            .onScrollGeometryChange(for: ConversationScrollPolicy.Metrics.self) { geometry in
                ConversationScrollPolicy.Metrics(
                    contentHeight: Double(geometry.contentSize.height),
                    containerHeight: Double(geometry.containerSize.height),
                    topInset: Double(geometry.contentInsets.top),
                    bottomInset: Double(geometry.contentInsets.bottom),
                    offset: Double(geometry.contentOffset.y),
                    // How far the content runs on below what the member sees. The container size leaves out the
                    // insets (the composer, the safe area) and the offset counts from minus the top inset, so the
                    // part the insets leave uncovered ends at offset + top inset + container height. Less than zero
                    // while the view is pulled past the bottom.
                    distanceFromBottom: Double(
                        geometry.contentSize.height
                            - (geometry.contentOffset.y + geometry.contentInsets.top + geometry.containerSize.height)
                    )
                )
            } action: { old, new in
                let command = box.policy.geometryChanged(
                    from: old,
                    to: new,
                    now: Date(),
                    isUserInteracting: box.isUserInteracting,
                    isProgrammaticAnimating: box.scrollPhase == .animating,
                    reduceMotion: reduceMotion
                )
                syncFollowsLatest()
                execute(command)
            }
            .overlay(alignment: .bottom) {
                Group {
                    if !followsLatest {
                        Button {
                            let command = box.policy.jumpToLatestTapped(reduceMotion: reduceMotion)
                            syncFollowsLatest()
                            execute(command, animation: AnymorphMotion.base)
                        } label: {
                            Image(systemName: "arrow.down")
                        }
                        .morphRound(diameter: 36, .floating)
                        .padding(.bottom, 12)
                        .transition(.opacity)
                        .help("최근 메시지로 이동")
                        .accessibilityLabel("최근 메시지로 이동")
                    }
                }
                .animation(AnymorphMotion.fast, value: followsLatest)
            }
    }
}

extension View {
    /// See `MorphConversationScroll`. `conversationID` names what the scroll view shows, so opening another
    /// conversation lands on its latest message.
    func morphConversationScroll(
        _ position: Binding<ScrollPosition>,
        conversationID: String = "",
        animatedScrollTrigger: Int = 0
    ) -> some View {
        modifier(MorphConversationScroll(
            position: position,
            conversationID: conversationID,
            animatedScrollTrigger: animatedScrollTrigger
        ))
    }
}
