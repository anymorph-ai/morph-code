#if os(macOS)
import SwiftUI
import MorphCore

/// Wraps Morph Code's conversation canvas so the minimal Overview panel sits cleanly beside the conversation
/// whenever the thread has Overview items and the canvas has room, without overlapping text or scrollbars.
/// When the window is narrow, the right inspector is open, or the thread has no Overview items, the panel stays
/// hidden until summoned with `⌥⌘O` or the header toggle button, floating as a dismissible overlay.
struct MorphCodeOverviewLayoutContainer<Content: View>: View {
    @Bindable var state: MorphAppState
    let topInset: CGFloat
    private let content: Content
    @State private var pendingDeletion: CodeThread?

    init(state: MorphAppState, topInset: CGFloat = 0, @ViewBuilder content: () -> Content) {
        self.state = state
        self.topInset = topInset
        self.content = content()
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            HStack(spacing: 0) {
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                MorphCodeOverviewInlineSlot(
                    state: state,
                    topInset: topInset,
                    onRequestDelete: { pendingDeletion = $0 }
                )
            }

            MorphCodeOverviewFloatingOverlay(
                state: state,
                topInset: topInset,
                onRequestDelete: { pendingDeletion = $0 }
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            MorphCodeOverviewSideEffects(state: state)
        }
        .onGeometryChange(for: Bool.self) { proxy in
            proxy.size.width >= CGFloat(CodeOverviewCardPolicy.inlineMinCanvasWidth)
        } action: { hasInlineRoom in
            let threshold = CGFloat(CodeOverviewCardPolicy.inlineMinCanvasWidth)
            let wasInlineRoom = state.codeOverviewCanvasWidth >= threshold
            if wasInlineRoom != hasInlineRoom {
                state.codeOverviewCanvasWidth = hasInlineRoom ? threshold : 0
            }
        }
        .morphDialog(item: $pendingDeletion) { side in
            MorphDialogContent(
                title: L("Delete Side Chat?"),
                message: L("The side chat “%@” will be deleted. The thread is not affected.", side.title),
                confirmTitle: L("Remove"),
                isDestructive: true,
                perform: { _ in
                    await state.deleteCodeSideChat(side)
                }
            )
        }
    }
}

@MainActor
private enum MorphCodeOverviewStateResolver {
    /// Resolves overview visibility using only the active thread's `CodeThreadBox.hasOverviewContent` scalar,
    /// avoiding whole-dictionary observation on `codeLiveRuns`, `codeDraftsByKey`, `codeMessagesByThread`,
    /// and `codeSideChatsByParent` on outer layout shells.
    static func resolve(state: MorphAppState) -> (parent: CodeThread?, presentation: CodeOverviewCardPresentation) {
        guard state.appMode == .code,
              state.codeDestination == .threads,
              let threadId = state.selectedCodeThreadId else {
            return (nil, .hidden)
        }
        let box = state.codeThreadBox(for: threadId)
        guard let parent = box.thread, !parent.isSideChat else {
            return (nil, .hidden)
        }
        let presentation = CodeOverviewCardPolicy.presentation(
            hasActiveThread: true,
            hasOverviewContent: box.hasOverviewContent,
            isInspectorPresented: state.isCodeInspectorPresented,
            canvasWidth: Double(state.codeOverviewCanvasWidth),
            isHiddenForThread: state.codeOverviewHiddenThreadIds.contains(parent.id),
            isExplicitlyShown: state.isCodeOverviewExplicitlyShown
        )
        return (parent, presentation)
    }
}

private struct MorphCodeOverviewSideEffects: View {
    let state: MorphAppState

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onChange(of: state.selectedCodeThreadId) { _, _ in
                if state.isCodeOverviewExplicitlyShown {
                    state.isCodeOverviewExplicitlyShown = false
                }
            }
            .onChange(of: state.isCodeInspectorPresented) { _, isPresented in
                if isPresented && state.isCodeOverviewExplicitlyShown {
                    state.isCodeOverviewExplicitlyShown = false
                }
            }
    }
}

private struct MorphCodeOverviewInlineSlot: View {
    @Bindable var state: MorphAppState
    let topInset: CGFloat
    let onRequestDelete: (CodeThread) -> Void

    var body: some View {
        let resolved = MorphCodeOverviewStateResolver.resolve(state: state)
        if resolved.presentation == .inlineSide, let parent = resolved.parent {
            let topOffset = 12 + topInset + state.codeTopBannerNoticeOffset
            MorphCodeOverviewCard(
                state: state,
                parent: parent,
                isOverlay: false,
                onRequestDelete: onRequestDelete
            )
            .padding(.top, topOffset)
            .padding(.bottom, 12)
            .padding(.trailing, 12)
            .padding(.leading, 4)
            .frame(width: CodeOverviewCardPolicy.inlineSlotWidth)
            .frame(maxHeight: .infinity, alignment: .topTrailing)
        }
    }
}

private struct MorphCodeOverviewFloatingOverlay: View {
    @Bindable var state: MorphAppState
    let topInset: CGFloat
    let onRequestDelete: (CodeThread) -> Void

    var body: some View {
        let resolved = MorphCodeOverviewStateResolver.resolve(state: state)
        let isFloating = resolved.presentation == .floatingOverlay
        ZStack(alignment: .topTrailing) {
            if isFloating, let parent = resolved.parent {
                let topOffset = 12 + topInset + state.codeTopBannerNoticeOffset
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        state.dismissCodeOverview()
                    }

                MorphCodeOverviewCard(
                    state: state,
                    parent: parent,
                    isOverlay: true,
                    onRequestDelete: onRequestDelete
                )
                .padding(.top, topOffset)
                .padding(.bottom, 12)
                .padding(.trailing, 12)
                .transition(.opacity)
            }
        }
        .animation(AnymorphMotion.fast, value: isFloating)
    }
}

/// Minimal thread Overview card structured by collapsible sections (currently Side Chats, extensible for future sections).
private struct MorphCodeOverviewCard: View {
    @Bindable var state: MorphAppState
    let parent: CodeThread
    let isOverlay: Bool
    let onRequestDelete: (CodeThread) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredRowId: String?
    @State private var isNewSideChatHovered = false
    @State private var isSectionHeaderHovered = false
    @State private var isSideChatsCollapsed = false
    @State private var isSideChatsExpanded = false

    var body: some View {
        let sideChats = state.codeOverviewSideChatItems(of: parent.id)
        let cardShape = RoundedRectangle(cornerRadius: isOverlay ? AnymorphRadius.xxl : AnymorphRadius.xl, style: .continuous)

        let cardBody = VStack(alignment: .leading, spacing: 0) {
            Text(L("Overview"))
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.bottom, 8)

            if sideChats.isEmpty {
                emptyState
            } else {
                sideChatsSection(items: sideChats)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 10)
        .frame(width: CodeOverviewCardPolicy.cardWidth, alignment: .leading)

        Group {
            if isOverlay {
                cardBody
                    .morphFloatingGlass(.popover, in: cardShape)
            } else {
                cardBody
                    .background(cardShape.fill(AnymorphColor.bgCard))
                    .clipShape(cardShape)
                    .overlay(cardShape.strokeBorder(AnymorphColor.strokeLight, lineWidth: 1))
                    .shadow(color: cardShadowColor, radius: 4, x: 0, y: 2)
            }
        }
        .onChange(of: parent.id) { _, _ in
            isSideChatsCollapsed = false
            isSideChatsExpanded = false
            hoveredRowId = nil
        }
    }

    private var cardShadowColor: Color {
        colorScheme == .light ? AnymorphColor.cardShadow : .clear
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("No items yet"))
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary)
                .padding(.horizontal, 6)
                .padding(.bottom, 2)

            Button {
                Task { await state.showCodeSideChat(for: parent) }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "bubble.left")
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                        .frame(width: 14, height: 14)
                    Text(L("New Side Chat"))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text("⌥⌘S")
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                        .fill(isNewSideChatHovered ? hoverFill : .clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous))
            }
            .buttonStyle(.morphPlain)
            .onHover { isNewSideChatHovered = $0 }
        }
    }

    private func sideChatsSection(items: [CodeOverviewSideChatItem]) -> some View {
        let limit = CodeOverviewCardPolicy.collapsedRowLimit
        let visibleItems = isSideChatsExpanded ? items : Array(items.prefix(limit))
        let hasOverflow = items.count > limit

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Button {
                    withAnimation(AnymorphMotion.fast) {
                        isSideChatsCollapsed.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(L("Side Chats"))
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                            .lineLimit(1)
                        Text("\(items.count)")
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, tabular: true)
                        if isSideChatsCollapsed {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8.5, weight: .medium))
                                .foregroundStyle(AnymorphColor.fgQuaternary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)

                Spacer(minLength: 4)

                Button {
                    Task { await state.showCodeSideChat(for: parent, newChat: true) }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .regular))
                        .foregroundStyle(isSectionHeaderHovered ? AnymorphColor.fgSecondary : AnymorphColor.fgQuaternary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .help("\(L("New Side Chat")) (⌥⌘S)")
                .accessibilityLabel(L("New Side Chat"))
            }
            .padding(.horizontal, 6)
            .padding(.bottom, isSideChatsCollapsed ? 0 : 4)
            .onHover { isSectionHeaderHovered = $0 }

            if !isSideChatsCollapsed {
                let rowsList = VStack(alignment: .leading, spacing: 1) {
                    ForEach(visibleItems) { item in
                        sideChatRow(item)
                    }
                    if hasOverflow {
                        Button {
                            withAnimation(AnymorphMotion.fast) {
                                isSideChatsExpanded.toggle()
                            }
                        } label: {
                            Text(isSideChatsExpanded ? L("Show less") : L("See all"))
                                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.morphPlain)
                    }
                }

                let totalRowCount = visibleItems.count + (hasOverflow ? 1 : 0)
                let maxVisibleRows = 9
                MorphCodeOverviewCappedHeightLayout(
                    maxHeight: CodeOverviewCardPolicy.maxSectionListHeight
                ) {
                    if totalRowCount <= maxVisibleRows {
                        rowsList
                    } else {
                        ScrollView {
                            rowsList
                        }
                        .scrollIndicators(.never)
                    }
                }
            }
        }
    }

    private func sideChatRow(_ item: CodeOverviewSideChatItem) -> some View {
        let isHovered = hoveredRowId == item.id

        return Button {
            state.openCodeSideChatFromOverview(item.thread)
        } label: {
            HStack(spacing: 7) {
                Group {
                    if item.isRunning {
                        MorphAntigravityDots(dotSize: 1.6, spacing: 1.6)
                    } else {
                        Image(systemName: "bubble.left")
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(item.isOpen ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                    }
                }
                .frame(width: 14, height: 14)

                MorphThreadTitle(title: item.title, threadId: item.thread.id) { name in
                    Text(name)
                        .anymorphText(
                            .footnote,
                            weight: item.isOpen ? .emphasis : .base,
                            holdingWidthAt: .emphasis,
                            color: item.isOpen ? AnymorphColor.fgPrimary : AnymorphColor.fgSecondary,
                            alignment: .leading
                        )
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.vertical, 4.5)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                    .fill(rowBackground(isOpen: item.isOpen, isHovered: isHovered))
            )
            .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous))
        }
        .buttonStyle(.morphPlain)
        .onHover { hovering in
            if hovering {
                hoveredRowId = item.id
            } else if hoveredRowId == item.id {
                hoveredRowId = nil
            }
        }
        .contextMenu {
            Button {
                state.openCodeSideChatFromOverview(item.thread)
            } label: {
                Label(L("Open Side Chat"), systemImage: "bubble.left")
            }
            Button {
                Task { await state.continueCodeSideChatAsThread(item.thread) }
            } label: {
                Label(L("Continue as Thread"), systemImage: "arrow.up.forward.square")
            }
            .disabled(!item.canPromote)
            Divider()
            Button(role: .destructive) {
                onRequestDelete(item.thread)
            } label: {
                Label(L("Delete Side Chat"), systemImage: "trash")
            }
        }
    }

    private var hoverFill: Color {
        isOverlay ? AnymorphColor.glassRowHighlight : AnymorphColor.bgHover
    }

    private func rowBackground(isOpen: Bool, isHovered: Bool) -> Color {
        if isHovered {
            return hoverFill
        }
        if isOpen {
            return isOverlay ? AnymorphColor.glassPillPressed : AnymorphColor.bgSelected
        }
        return .clear
    }
}

/// Caps a section list's height without forcing vertical expansion when content is shorter than `maxHeight`.
/// Unlike `.frame(maxHeight:)`, which expands up to the limit and centers shorter children inside empty space,
/// this layout hugs short lists tightly while capping tall expanded lists and respecting short windows.
private struct MorphCodeOverviewCappedHeightLayout: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let availableHeight = proposal.height.map(Double.init)
        let limit = CGFloat(
            CodeOverviewCardPolicy.sectionListHeightLimit(
                availableHeight: availableHeight,
                maxHeight: Double(maxHeight)
            )
        )
        let childSize = child.sizeThatFits(
            ProposedViewSize(width: proposal.width, height: limit)
        )
        let resolvedHeight = CGFloat(
            CodeOverviewCardPolicy.resolvedSectionListHeight(
                measuredHeight: Double(childSize.height),
                availableHeight: availableHeight,
                maxHeight: Double(maxHeight)
            )
        )
        return CGSize(width: childSize.width, height: resolvedHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        child.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}
#endif
