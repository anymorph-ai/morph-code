import SwiftUI
import MorphCore

/// The inspector's Side Chat tab: one of the open thread's side chats, with a bar to pick another, start a new one,
/// continue it as a thread or delete it. The conversation below is the thread view bound to the side chat, with its
/// own composer, so it streams, asks for approvals and queues follow-ups like any thread while the thread beside it
/// keeps running.
struct MorphCodeSideChatPane: View {
    @Bindable var state: MorphAppState
    let parent: CodeThread?
    @State private var pendingDeletion: CodeThread?

    private var openSide: CodeThread? {
        parent.flatMap { state.openCodeSideChat(for: $0.id) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let parent, !parent.isSideChat {
                sideChatBar(parent: parent)
                if let side = openSide {
                    MorphCodeWorkspaceView(state: state, boundThreadId: side.id)
                        .id(side.id)
                        .overlay {
                            if isEmpty(side) {
                                introduction
                                    .allowsHitTesting(false)
                                    .transition(.opacity)
                            }
                        }
                } else {
                    Spacer(minLength: 0)
                }
            } else {
                placeholder(L("Open a thread to ask about it on the side."))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AnymorphColor.bgBase)
        // A side chat is made only while the panel shows, so looking at other threads leaves no empty ones behind.
        .task(id: "\(parent?.id ?? "")|\(state.isCodeSideChatShown)|\(state.localBridgeOnline)|\(openSide == nil)") {
            guard state.isCodeSideChatShown, state.localBridgeOnline,
                  let parent, !parent.isSideChat, openSide == nil else { return }
            await state.ensureCodeSideChat(parent: parent, fresh: false)
        }
        .morphDialog(item: $pendingDeletion) { side in
            MorphDialogContent(
                title: L("Delete Side Chat?"),
                message: L("The side chat “%@” will be deleted. The thread is not affected.", side.title),
                confirmTitle: L("Remove"),
                isDestructive: true
            ) { _ in
                await state.deleteCodeSideChat(side)
            }
        }
    }

    private func isEmpty(_ side: CodeThread) -> Bool {
        state.codeLiveRuns[side.id] == nil
            && (state.codeMessagesByThread[side.id]?.isEmpty ?? true)
            && MorphAppState.isUnaskedSideChat(side)
    }

    // MARK: Bar

    private func sideChatBar(parent: CodeThread) -> some View {
        let sides = state.codeSideChats(of: parent.id)
        let open = openSide
        return HStack(spacing: 6) {
            MorphDropdown(placement: .belowLeading, width: 280, name: "side-chats") {
                ForEach(sides) { side in
                    MorphMenuItem(
                        MorphAppState.isUnaskedSideChat(side) ? L("New Side Chat") : side.title,
                        subtitle: MorphPalette.timeLabel(side.updatedAt),
                        icon: .symbol(state.codeLiveRuns[side.id] != nil ? "ellipsis.bubble" : "bubble.left"),
                        isSelected: side.id == open?.id,
                        id: side.id
                    ) {
                        state.selectCodeSideChat(side)
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(open.map { MorphAppState.isUnaskedSideChat($0) ? L("New Side Chat") : $0.title } ?? L("Side Chat"))
                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                }
                .padding(.horizontal, 6)
                .frame(height: 24)
                .contentShape(Rectangle())
            }
            .disabled(sides.count < 2)
            .help(L("Side Chats of This Thread"))

            Spacer(minLength: 4)

            barButton(symbol: "square.and.pencil", help: L("New Side Chat")) {
                Task { await state.showCodeSideChat(newChat: true) }
            }
            .disabled(open.map(MorphAppState.isUnaskedSideChat) ?? true)

            barButton(symbol: "arrow.up.forward.square", help: L("Continue as Thread")) {
                if let open {
                    Task { await state.continueCodeSideChatAsThread(open) }
                }
            }
            .disabled(open == nil || open.map(MorphAppState.isUnaskedSideChat) == true || open.map { state.codeLiveRuns[$0.id] != nil } == true)

            barButton(symbol: "trash", help: L("Delete Side Chat")) {
                pendingDeletion = open
            }
            .disabled(open == nil)
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AnymorphColor.strokeLight).frame(height: 1)
        }
    }

    private func barButton(symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(AnymorphColor.fgSecondary)
        }
        .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
        .help(help)
        .accessibilityLabel(help)
    }

    // MARK: Empty states

    private var introduction: some View {
        VStack(spacing: 8) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(AnymorphColor.fgTertiary)
            Text(L("Ask about this thread"))
                .anymorphText(.body, weight: .emphasis, color: AnymorphColor.fgPrimary)
            Text(L("Side chats know the thread’s conversation and what it is doing now, but nothing here reaches it. They only read and never change files."))
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 300)
        .padding(.horizontal, 24)
        .padding(.bottom, 80)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
