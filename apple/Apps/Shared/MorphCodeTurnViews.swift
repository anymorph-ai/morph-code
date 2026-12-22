import SwiftUI
import MorphCore

// Morph Code turns in Codex's manner: what the agent did folds into short lines, and the answer reads in full.

/// A turn's work log: tool steps, approvals, Q&A records, and intermediate notes along a clean timeline.
/// Verbose raw chain-of-thought (`thinking`) is intentionally omitted, matching Claude/Codex UI.
struct CodeWorkLogView: View {
    let items: [CodeWorkItem]
    /// When true (inside an opened finished-turn summary), expands step groups directly onto one rail
    /// instead of nesting a second disclosure chevron.
    var flattenSteps = false
    var lazy = false
    var modelOptions: [CodeModelOption] = []
    var messageId: String? = nil
    var quoteJumpTarget: CodeMessageQuoteJumpTarget? = nil
    var imageLoader: ((String) async -> Data?)? = nil
    var onTapImage: ((String, Data) -> Void)? = nil
    var onTapImageSource: ((String, Data, String?, String?) -> Void)? = nil

    var body: some View {
        let subagents = CodeSubagentTree(items: items)
        Group {
            if lazy {
                LazyVStack(alignment: .leading, spacing: 6) {
                    workItemsContent(subagents: subagents)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    workItemsContent(subagents: subagents)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func workItemsContent(subagents: CodeSubagentTree) -> some View {
        ForEach(items) { item in
            switch item {
            case .note(let block):
                let noteTarget: CodeMessageQuoteJumpTarget? = (quoteJumpTarget?.location.container == .note(blockId: block.id))
                    ? quoteJumpTarget
                    : nil
                CodeNoteText(
                    text: block.content ?? "",
                    messageId: messageId,
                    blockId: block.id,
                    quoteJumpTarget: noteTarget,
                    imageLoader: imageLoader,
                    onTapImage: onTapImage,
                    onTapImageSource: onTapImageSource
                )
                .equatable()
                .environment(\.morphQuoteSource, messageId.map {
                    MorphQuoteSource(messageId: $0, kind: CodeQuote.SourceKind.note, blockId: block.id)
                })
            case .thinking:
                EmptyView()
            case .steps(let steps):
                ForEach(subagents.segments(steps)) { segment in
                    switch segment {
                    case .subagent(let parent):
                        CodeSubagentCard(parent: parent, tree: subagents, modelOptions: modelOptions)
                    case .run(let run):
                        if flattenSteps {
                            ForEach(run) { step in
                                CodeStepRow(step: step).equatable()
                            }
                        } else {
                            CodeStepGroupRow(steps: run).equatable()
                        }
                    }
                }
            case .approval(let block):
                CodeApprovalLine(block: block)
            case .question(let block):
                CodeQuestionLine(block: block)
            case .userInput(let block):
                CodeUserInputLine(block: block)
            case .compaction(let block):
                CodeCompactionDividerView(meta: block.compaction)
            case .modelSwitch(let block):
                if let change = CodeModelSwitch.fromBlock(block.modelSwitch, options: modelOptions) {
                    CodeModelSwitchDividerView(change: change)
                }
            }
        }
    }
}

/// Quiet centered hairline divider marking where context was compacted (matching Codex, Claude Code, and
/// Antigravity). Never dumps internal fallback summaries or revert icons into the chat stream.
struct CodeCompactionDividerView: View {
    let meta: CodeCompactionMeta?

    private var label: String {
        CodeTurnSummary.compactionLabel(for: meta)
    }

    var body: some View {
        CodeTranscriptDivider(systemImage: "arrow.down.right.and.arrow.up.left", label: label)
    }
}

/// The divider where a thread changed model or effort, "Gemini 4 Neon High → Claude Opus 5.5 High", drawn as the
/// compaction divider is, with each engine's logo before its model as the composer's model button shows it.
struct CodeModelSwitchDividerView: View {
    let change: CodeModelSwitch

    var body: some View {
        CodeTranscriptDividerLine {
            HStack(spacing: 6) {
                side(change.from, model: change.fromModel)
                Text("→")
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary)
                side(change.to, model: change.toModel)
            }
        }
        .accessibilityLabel(L("Model changed from %1$@ to %2$@", change.from, change.to))
    }

    private func side(_ name: String, model: String) -> some View {
        HStack(spacing: 4) {
            if let brand = MorphBrand(codeModelId: model) {
                MorphBrandMark(brand, size: 11, color: AnymorphColor.fgTertiary)
            } else {
                Image(systemName: "sparkles")
                    .font(.system(size: 10, weight: .regular))
            }
            Text(name)
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

/// A quiet centered hairline with an icon and a short label, marking a boundary in the conversation.
struct CodeTranscriptDivider: View {
    let systemImage: String
    let label: String

    var body: some View {
        CodeTranscriptDividerLine {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .regular))
                Text(label)
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .accessibilityLabel(label)
    }
}

/// Hairlines on both sides of a divider's center. A center too long for a phone takes the room from the lines first,
/// then shortens.
struct CodeTranscriptDividerLine<Center: View>: View {
    @ViewBuilder let center: Center

    var body: some View {
        HStack(spacing: 10) {
            Rectangle()
                .fill(AnymorphColor.strokeBase)
                .frame(height: 1)
                .frame(minWidth: 12)
            center
                .foregroundStyle(AnymorphColor.fgTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            Rectangle()
                .fill(AnymorphColor.strokeBase)
                .frame(height: 1)
                .frame(minWidth: 12)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

/// Content with quiet icon actions under it, as Codex puts copy and edit under a request and copy and the time under
/// an answer. Reserve the strip's space on Mac; touch always shows it.
struct CodeHoverActions<Content: View, Actions: View>: View {
    var alignment: HorizontalAlignment = .trailing
    let content: Content
    let actions: Actions

    init(
        alignment: HorizontalAlignment = .trailing,
        @ViewBuilder content: () -> Content,
        @ViewBuilder actions: () -> Actions
    ) {
        self.alignment = alignment
        self.content = content()
        self.actions = actions()
    }

    var body: some View {
        CodeHoverRevealContainer(alignment: alignment, content: content, actions: actions)
    }
}

@MainActor
@Observable
private final class CodeHoverRevealState {
    var hovered = false
}

@MainActor
private func codeTurnIsLiveScrolling() -> Bool {
    MorphLiveScrollState.isAnyConversationLiveScrolling
}

/// Leaf hover background modifier so hovering disclosure headers never re-evaluates parent rows or work logs.
private struct CodeHoverPlate: ViewModifier {
    var cornerRadius: CGFloat = AnymorphRadius.sm
    @State private var hovered = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(shape.fill(hovered ? AnymorphColor.bgSubtle : .clear))
            .contentShape(shape)
            .onHover { isInside in
                if codeTurnIsLiveScrolling() {
                    if !isInside && hovered {
                        hovered = false
                    }
                    return
                }
                if hovered != isInside {
                    hovered = isInside
                }
            }
    }
}

/// Isolates hover and focus updates into a tiny leaf action strip so pointer movement or scrolling
/// never re-diffs `content` (the message Markdown body) and never triggers mid-scroll hover storms.
private struct CodeHoverRevealContainer<Content: View, Actions: View>: View {
    let alignment: HorizontalAlignment
    let content: Content
    let actions: Actions
    @State private var hoverState = CodeHoverRevealState()

    var body: some View {
        VStack(alignment: alignment, spacing: 4) {
            content
            CodeHoverRevealActionStrip(hoverState: hoverState, actions: actions)
        }
        .contentShape(Rectangle())
        .onHover { isInside in
            if MorphLiveScrollState.isAnyConversationLiveScrolling {
                if !isInside && hoverState.hovered {
                    hoverState.hovered = false
                }
                return
            }
            if hoverState.hovered != isInside {
                hoverState.hovered = isInside
            }
        }
    }
}

private struct CodeHoverRevealActionStrip<Actions: View>: View {
    let hoverState: CodeHoverRevealState
    let actions: Actions
    @FocusState private var focused: Bool
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    var body: some View {
        let hovered = hoverState.hovered
        let visible = hovered || focused || voiceOver
        HStack(spacing: 2) {
            actions
        }
        .focused($focused)
        .opacity(visible ? 1 : 0)
        .animation(MorphLiveScrollState.isAnyConversationLiveScrolling ? nil : AnymorphMotion.fast, value: hovered)
    }
}

/// Codex-style completed work header above an answer:
/// - Simple replies (no tools/approvals/questions): quiet muted "Worked for 7s" with no raw thinking dump.
/// - Coding turns with real actions: "Worked for 14s · Read 3 files · Ran 1 command >" opening a single clean rail.
struct CodeWorkedRow: View, Equatable {
    let seconds: Int?
    let items: [CodeWorkItem]
    var derived: CodeTurnDerived? = nil
    var modelOptions: [CodeModelOption] = []
    var messageId: String? = nil
    var quoteJumpTarget: CodeMessageQuoteJumpTarget? = nil
    var imageLoader: ((String) async -> Data?)? = nil
    var onTapImage: ((String, Data) -> Void)? = nil
    var onTapImageSource: ((String, Data, String?, String?) -> Void)? = nil
    private let hasImageLoader: Bool
    @State private var expanded = false

    init(
        seconds: Int?,
        items: [CodeWorkItem],
        derived: CodeTurnDerived? = nil,
        modelOptions: [CodeModelOption] = [],
        messageId: String? = nil,
        quoteJumpTarget: CodeMessageQuoteJumpTarget? = nil,
        imageLoader: ((String) async -> Data?)? = nil,
        onTapImage: ((String, Data) -> Void)? = nil,
        onTapImageSource: ((String, Data, String?, String?) -> Void)? = nil
    ) {
        self.seconds = seconds
        self.items = items
        self.derived = derived
        self.modelOptions = modelOptions
        self.messageId = messageId
        self.quoteJumpTarget = quoteJumpTarget
        self.imageLoader = imageLoader
        self.onTapImage = onTapImage
        self.onTapImageSource = onTapImageSource
        self.hasImageLoader = imageLoader != nil
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.seconds == rhs.seconds
            && lhs.items == rhs.items
            && lhs.modelOptions == rhs.modelOptions
            && lhs.messageId == rhs.messageId
            && lhs.quoteJumpTarget == rhs.quoteJumpTarget
            && lhs.hasImageLoader == rhs.hasImageLoader
    }

    /// Real work entries (tools, approvals, Q&A, intermediate notes) excluding raw thinking dumps.
    private var visibleItems: [CodeWorkItem] {
        items.filter {
            if case .thinking = $0 { return false }
            return true
        }
    }

    private static func collectSteps(from visibleItems: [CodeWorkItem]) -> [CodeTurnBlock] {
        visibleItems.flatMap { item -> [CodeTurnBlock] in
            if case .steps(let s) = item { return s }
            return []
        }
    }

    private static func summaryTitle(seconds: Int?, visible: [CodeWorkItem], derived: CodeTurnDerived?) -> String {
        if let seconds, seconds > 0 {
            return L("Worked for %@", CodeTurnSummary.durationLabel(seconds: seconds))
        }
        if let derived, derived.stepGroupsByItemId.count == 1, let single = derived.stepGroupsByItemId.values.first {
            return single.groupedSummary
        }
        let allSteps = collectSteps(from: visible)
        if !allSteps.isEmpty {
            return CodeTurnDerivedCache.shared.groupedSummary(for: allSteps, languageCode: MorphLocalization.activeCode)
        }
        return L("Work log")
    }

    var body: some View {
        let visible = visibleItems
        if visible.isEmpty {
            if let seconds, seconds > 0 {
                Text(L("Worked for %@", CodeTurnSummary.durationLabel(seconds: seconds)))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
            }
        } else {
            let title = Self.summaryTitle(seconds: seconds, visible: visible, derived: derived)
            let providers: [String] = derived?.providers
                ?? CodeTurnDerivedCache.shared.providers(for: Self.collectSteps(from: visible))
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(AnymorphMotion.base) { expanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Text(title)
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                            .lineLimit(1)
                        CodeProviderMarks(providers: providers)
                        CodeDisclosureChevron(expanded: expanded)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .modifier(CodeHoverPlate())
                }
                .buttonStyle(.morphPlain)
                .padding(.horizontal, -6)

                if expanded {
                    CodeScrollableRail(verticalPadding: 2, railInset: 6) {
                        CodeWorkLogView(
                            items: visible,
                            flattenSteps: false,
                            lazy: true,
                            modelOptions: modelOptions,
                            messageId: messageId,
                            quoteJumpTarget: quoteJumpTarget,
                            imageLoader: imageLoader,
                            onTapImage: onTapImage,
                            onTapImageSource: onTapImageSource
                        )
                    }
                    .transition(.opacity)
                }
            }
            .onAppear {
                if case .note = quoteJumpTarget?.location.container, !expanded {
                    expanded = true
                }
            }
            .onChange(of: quoteJumpTarget?.seq) { _, _ in
                if case .note = quoteJumpTarget?.location.container, !expanded {
                    expanded = true
                }
            }
        }
    }
}

/// Equatable wrapper around a single live `.steps` group so text-delta updates short-circuit in O(1)
/// via `stepItemsRevision` without recomputing `CodeSubagentTree.segments` or diffing step rows.
private struct CodeLiveStepsSegmentView: View, Equatable {
    let groupId: String
    let stepItemsRevision: Int
    let steps: [CodeTurnBlock]
    let subagentTree: CodeSubagentTree
    let modelOptions: [CodeModelOption]

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.groupId == rhs.groupId
            && lhs.stepItemsRevision == rhs.stepItemsRevision
            && lhs.steps.count == rhs.steps.count
            && lhs.modelOptions == rhs.modelOptions
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(subagentTree.segments(steps)) { segment in
                switch segment {
                case .subagent(let parent):
                    CodeSubagentCard(parent: parent, tree: subagentTree, modelOptions: modelOptions)
                case .run(let run):
                    CodeStepGroupRow(steps: run).equatable()
                }
            }
        }
    }
}

/// Chronological live progress feed shown while a turn runs (Codex-style): intermediate commentary notes stay
/// visible while each consecutive run of tool steps collapses into one compact expandable summary line
/// (`CodeStepGroupRow`), avoiding a noisy per-tool dump. Once the turn finishes, everything folds into
/// `CodeWorkedRow`.
private struct CodeLiveWorkFeedView<UserInput: View>: View, Equatable {
    let items: [CodeWorkItem]
    let stepItemsRevision: Int
    let subagentTree: CodeSubagentTree
    /// The text block still being written, drawn without the raw markers of its unfinished last line.
    var streamingBlockId: String?
    var streamingTextState: CodeLiveStreamingTextState? = nil
    var modelOptions: [CodeModelOption] = []
    var imageLoader: ((String) async -> Data?)? = nil
    var onTapImage: ((String, Data) -> Void)? = nil
    var onTapImageSource: ((String, Data, String?, String?) -> Void)? = nil
    private let hasImageLoader: Bool
    @ViewBuilder let userInput: (CodeTurnBlock) -> UserInput

    init(
        items: [CodeWorkItem],
        stepItemsRevision: Int,
        subagentTree: CodeSubagentTree,
        streamingBlockId: String? = nil,
        streamingTextState: CodeLiveStreamingTextState? = nil,
        modelOptions: [CodeModelOption] = [],
        imageLoader: ((String) async -> Data?)? = nil,
        onTapImage: ((String, Data) -> Void)? = nil,
        onTapImageSource: ((String, Data, String?, String?) -> Void)? = nil,
        @ViewBuilder userInput: @escaping (CodeTurnBlock) -> UserInput
    ) {
        self.items = items
        self.stepItemsRevision = stepItemsRevision
        self.subagentTree = subagentTree
        self.streamingBlockId = streamingBlockId
        self.streamingTextState = streamingTextState
        self.modelOptions = modelOptions
        self.imageLoader = imageLoader
        self.onTapImage = onTapImage
        self.onTapImageSource = onTapImageSource
        self.hasImageLoader = imageLoader != nil
        self.userInput = userInput
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.stepItemsRevision == rhs.stepItemsRevision,
              lhs.streamingBlockId == rhs.streamingBlockId,
              lhs.streamingTextState == rhs.streamingTextState,
              lhs.hasImageLoader == rhs.hasImageLoader,
              lhs.modelOptions == rhs.modelOptions,
              lhs.items.count == rhs.items.count else {
            return false
        }
        // Step items are revision-gated by `stepItemsRevision`; compare remaining items for exact parity.
        for (a, b) in zip(lhs.items, rhs.items) {
            if case .steps = a, case .steps = b {
                if a.id != b.id { return false }
                continue
            }
            if a != b { return false }
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(items) { item in
                switch item {
                case .note(let block):
                    let isStreamingBlock = block.id == streamingBlockId
                    let blockStreamingState = (isStreamingBlock && streamingTextState?.blockId == block.id)
                        ? streamingTextState
                        : nil
                    CodeNoteText(
                        text: block.content ?? "",
                        isStreaming: isStreamingBlock,
                        streamingState: blockStreamingState,
                        blockId: block.id,
                        imageLoader: imageLoader,
                        onTapImage: onTapImage,
                        onTapImageSource: onTapImageSource
                    )
                        .equatable()
                case .thinking:
                    EmptyView()
                case .steps(let steps):
                    CodeLiveStepsSegmentView(
                        groupId: item.id,
                        stepItemsRevision: stepItemsRevision,
                        steps: steps,
                        subagentTree: subagentTree,
                        modelOptions: modelOptions
                    )
                    .equatable()
                case .approval(let block):
                    CodeApprovalLine(block: block)
                case .question(let block):
                    CodeQuestionLine(block: block)
                case .userInput(let block):
                    userInput(block)
                        .morphSubmitRise(distance: 14, initialScale: 1.0)
                case .compaction(let block):
                    CodeCompactionDividerView(meta: block.compaction)
                case .modelSwitch(let block):
                    if let change = CodeModelSwitch.fromBlock(block.modelSwitch, options: modelOptions) {
                        CodeModelSwitchDividerView(change: change)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A running turn in Codex's manner:
/// - Commentary notes, tool calls, commands, subagents, approvals, Q&A, and steered messages appear live in
///   chronological order as the agent works. Text the agent is still writing streams in as a secondary note too, so
///   it keeps its look and place when the next step arrives.
/// - The shimmering live status line (`Working..`, `Reading · File.swift`, or the current reasoning title) anchors
///   the active edge when tools or thinking run, and writing dots sit under text that is streaming.
/// - On completion, `CodeWorkedRow` cleanly folds all intermediate work into a single collapsed summary row above
///   the final answer, the only text in the answer's primary style.
struct CodeLiveTurnView<UserInput: View, ApprovalCard: View, QuestionCard: View>: View {
    let run: CodeLiveRun
    var modelOptions: [CodeModelOption] = []
    var imageLoader: ((String) async -> Data?)? = nil
    var onTapImage: ((String, Data) -> Void)? = nil
    var onTapImageSource: ((String, Data, String?, String?) -> Void)? = nil
    let onStop: () -> Void
    var onSubmitSecret: ((CodeTurnBlock, String) async -> Bool)? = nil
    var onDeclineSecret: ((CodeTurnBlock) async -> Void)? = nil
    /// A message the member sent into the turn, with its images.
    @ViewBuilder let userInput: (CodeTurnBlock) -> UserInput
    @ViewBuilder let approvalCard: (CodeApproval) -> ApprovalCard
    @ViewBuilder let questionCard: (CodeUserQuestion) -> QuestionCard
    @State private var showWorkLog = true

    var body: some View {
        let snapshot = run.renderSnapshot
        let layout = snapshot.layout
        let hasLiveFeed = !layout.feedItems.isEmpty
        let needsAttentionStatus = run.isCancelling
            || run.question != nil
            || layout.hasPendingSecret
            || layout.hasRunningPreview
        // The card already names the pending action. A folded log has its own header above it.
        let reviewing = run.approval != nil && !run.isCancelling
        let showsStatusFooter = !reviewing && layout.showsStatusFooter(needsAttention: needsAttentionStatus)
        let streamingBlockId: String? = {
            if let stateId = snapshot.streamingTextState?.blockId {
                return stateId
            }
            guard layout.isStreamingText else { return nil }
            for item in layout.feedItems.reversed() {
                if case .note(let block) = item {
                    return block.id
                }
            }
            return nil
        }()

        // The turn, then the row the finished answer's actions take, spaced as CodeHoverActions spaces them.
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 12) {
                if hasLiveFeed {
                    if showWorkLog {
                        CodeLiveWorkFeedView(
                            items: layout.feedItems,
                            stepItemsRevision: snapshot.stepItemsRevision,
                            subagentTree: run.cachedSubagentTree,
                            streamingBlockId: streamingBlockId,
                            streamingTextState: snapshot.streamingTextState,
                            modelOptions: modelOptions,
                            imageLoader: imageLoader,
                            onTapImage: onTapImage,
                            onTapImageSource: onTapImageSource,
                            userInput: userInput
                        )
                        .equatable()
                        .transition(.opacity)
                    } else {
                        // Even when the user manually folds live work, keep steered user messages and model switches visible.
                        ForEach(layout.feedItems) { item in
                            switch item {
                            case .userInput(let block):
                                userInput(block)
                                    .morphSubmitRise(distance: 14, initialScale: 1.0)
                            case .modelSwitch(let block):
                                if let change = CodeModelSwitch.fromBlock(block.modelSwitch, options: modelOptions) {
                                    CodeModelSwitchDividerView(change: change)
                                }
                            default:
                                EmptyView()
                            }
                        }
                        if !showsStatusFooter {
                            collapsedLiveWorkHeader(feedItems: layout.feedItems)
                        }
                    }
                }

                let liveImageItems = layout.liveImages.compactMap { imgBlock -> (block: CodeTurnBlock, source: String)? in
                    guard let src = CodeTurnImageSupport.imageSource(for: imgBlock) else { return nil }
                    return (imgBlock, src)
                }
                if !liveImageItems.isEmpty {
                    MorphFlowLayout(spacing: 8, lineSpacing: 10) {
                        ForEach(liveImageItems, id: \.block.id) { item in
                            MorphInlineImageView(
                                source: item.source,
                                alt: "",
                                maxHeight: liveImageItems.count > 1
                                    ? MorphInlineImageView.groupedMaxHeight
                                    : MorphInlineImageView.singleMaxHeight,
                                loader: imageLoader,
                                onTap: { title, data in
                                    if let onTapImageSource {
                                        onTapImageSource(item.block.title ?? title, data, item.source, item.block.id)
                                    } else {
                                        onTapImage?(item.block.title ?? title, data)
                                    }
                                }
                            )
                        }
                    }
                }

                ForEach(layout.htmlPreviews) { previewBlock in
                    CodeHTMLPreviewBlockView(block: previewBlock)
                        .equatable()
                }

                ForEach(layout.secretRequests) { secretBlock in
                    CodeSecretRequestCard(
                        block: secretBlock,
                        onSubmit: onSubmitSecret.map { handler in { value in await handler(secretBlock, value) } },
                        onDecline: onDeclineSecret.map { handler in { await handler(secretBlock) } }
                    )
                }

                if let approval = run.approval {
                    approvalCard(approval)
                }
                if let question = run.question {
                    questionCard(question)
                }

                if showsStatusFooter {
                    liveStatusSection(
                        hasWorkLog: hasLiveFeed,
                        status: snapshot.status,
                        mascotState: snapshot.mascotState
                    )
                }
            }

            HStack(spacing: 10) {
                if layout.isStreamingText && !showsStatusFooter && !reviewing {
                    MorphMascotView(state: .writing, size: 20, tightCrop: true)
                }
            }
            .frame(height: AnymorphButtonSize.inline.height)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func liveStatusLabel(status: String, mascotState: MorphMascotState) -> some View {
        HStack(spacing: 6) {
            MorphMascotView(state: mascotState, size: 20, tightCrop: true)
            MorphShimmerText(status, scale: .footnote, weight: .base)
        }
    }

    private func collapsedLiveWorkHeader(feedItems: [CodeWorkItem]) -> some View {
        let allSteps = feedItems.flatMap { item -> [CodeTurnBlock] in
            if case .steps(let s) = item { return s }
            return []
        }
        let summary = allSteps.isEmpty
            ? L("Work log")
            : CodeTurnDerivedCache.shared.groupedSummary(for: allSteps, languageCode: MorphLocalization.activeCode)
        return Button {
            withAnimation(AnymorphMotion.base) { showWorkLog = true }
        } label: {
            HStack(spacing: 6) {
                Text(summary)
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                    .lineLimit(1)
                CodeProviderMarks(providers: CodeTurnDerivedCache.shared.providers(for: allSteps))
                CodeDisclosureChevron(expanded: false)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .modifier(CodeHoverPlate())
        }
        .buttonStyle(.morphPlain)
        .padding(.horizontal, -6)
    }

    @ViewBuilder
    private func liveStatusSection(
        hasWorkLog: Bool,
        status: String,
        mascotState: MorphMascotState
    ) -> some View {
        HStack(spacing: 10) {
            if !hasWorkLog {
                liveStatusLabel(status: status, mascotState: mascotState)
            } else {
                CodeLiveStatusToggleButton(
                    showWorkLog: showWorkLog,
                    onToggle: {
                        withAnimation(AnymorphMotion.base) { showWorkLog.toggle() }
                    }
                ) {
                    liveStatusLabel(status: status, mascotState: mascotState)
                }
            }
            Spacer(minLength: 8)
        }
    }
}

/// Leaf hover button for toggling the live work log so hovering never re-evaluates `CodeLiveTurnView.body`.
private struct CodeLiveStatusToggleButton<Label: View>: View {
    let showWorkLog: Bool
    let onToggle: () -> Void
    @ViewBuilder let label: Label
    @State private var hovered = false

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 6) {
                label
                if !showWorkLog || hovered {
                    Image(systemName: showWorkLog ? "chevron.up" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(AnymorphColor.fgQuaternary)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                    .fill(hovered ? AnymorphColor.bgSubtle : .clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous))
        }
        .buttonStyle(.morphPlain)
        .padding(.horizontal, -6)
        .onHover { isInside in
            if codeTurnIsLiveScrolling() {
                if !isInside && hovered {
                    hovered = false
                }
                return
            }
            if hovered != isInside {
                hovered = isInside
            }
        }
    }
}

/// Single-pass layout that hugs a vertical `ScrollView` to its content's natural height up to `maxHeight`,
/// eliminating the two-pass `0 -> maxHeight -> actual` flash and outer scroll jump when toggling short rails.
private struct CodeCappedScrollHeightLayout: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let natural = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CodeScrollableRailSizing.resolvedSize(
            proposedWidth: proposal.width,
            proposedHeight: proposal.height,
            naturalWidth: natural.width,
            naturalHeight: natural.height,
            maxHeight: maxHeight
        )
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

/// A hairline work-log container that hugs short content and caps long tool bursts at `maxHeight` with an
/// internal vertical scrollbar so toggling open a busy group never pushes the conversation off screen.
private struct CodeScrollableRail<Content: View>: View {
    static var defaultMaxHeight: CGFloat { 280 }

    var maxHeight: CGFloat = defaultMaxHeight
    var verticalPadding: CGFloat = 2
    var railInset: CGFloat = 7
    var anchorBottom: Bool = false
    @ViewBuilder let content: Content

    var body: some View {
        // Measure and cap in a single layout pass while keeping `ScrollView` mounted unconditionally so
        // crossing `maxHeight` never resets rows' disclosure state or flashes at `maxHeight` on frame 1.
        CodeCappedScrollHeightLayout(maxHeight: maxHeight) {
            ScrollView(.vertical) {
                content
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, verticalPadding)
                    .padding(.trailing, 8)
            }
            .defaultScrollAnchor(anchorBottom ? .bottom : .top, for: .initialOffset)
            .scrollIndicators(.visible, axes: .vertical)
            .scrollBounceBehavior(.basedOnSize)
        }
        .clipped()
        .padding(.leading, 14)
        .overlay(alignment: .leading) {
            Rectangle().fill(AnymorphColor.strokeBase).frame(width: 1)
        }
        .padding(.leading, railInset)
    }
}

/// One quiet T3-style summary line for a run of consecutive tool steps (no left status icon), opening into
/// individual cleaned steps only when tapped. Services the steps reached trail as logos.
struct CodeStepGroupRow: View, Equatable {
    let steps: [CodeTurnBlock]
    @State private var expanded = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.steps == rhs.steps
    }

    var body: some View {
        let summary = CodeTurnDerivedCache.shared.groupedSummary(for: steps, languageCode: MorphLocalization.activeCode)
        let providers = CodeTurnDerivedCache.shared.providers(for: steps)
        let hasRunning = steps.contains(where: \.isRunning)
        VStack(alignment: .leading, spacing: 2) {
            CodeStepGroupHeader(
                summary: summary,
                providers: providers,
                hasRunning: hasRunning,
                expanded: expanded,
                onToggle: {
                    withAnimation(AnymorphMotion.base) { expanded.toggle() }
                }
            )

            if expanded {
                CodeScrollableRail(
                    verticalPadding: 4,
                    railInset: 6,
                    anchorBottom: hasRunning
                ) {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(steps) { step in
                            CodeStepRow(step: step).equatable()
                        }
                    }
                }
                .transition(.opacity)
            }
        }
    }
}

/// Leaf header button for `CodeStepGroupRow` isolating hover state from `CodeTurnDerivedCache` and step-list diffing.
private struct CodeStepGroupHeader: View {
    let summary: String
    let providers: [String]
    let hasRunning: Bool
    let expanded: Bool
    let onToggle: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 6) {
                Text(summary)
                    .anymorphText(
                        .footnote,
                        weight: .base,
                        color: hovered ? AnymorphColor.fgSecondary : AnymorphColor.fgTertiary,
                        tabular: true
                    )
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                CodeProviderMarks(providers: providers)
                if hasRunning {
                    MorphAntigravityDots(dotSize: 1.8, spacing: 1.6)
                } else if hovered || expanded {
                    CodeDisclosureChevron(expanded: expanded)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                    .fill(hovered ? AnymorphColor.bgSubtle : .clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous))
        }
        .buttonStyle(.morphPlain)
        .padding(.horizontal, -6)
        .onHover { isInside in
            if codeTurnIsLiveScrolling() {
                if !isInside && hovered {
                    hovered = false
                }
                return
            }
            if hovered != isInside {
                hovered = isInside
            }
        }
    }
}

/// A compact action and target. Render sources only after disclosure; shell commands retain their output tail.
struct CodeStepRow: View, Equatable {
    let step: CodeTurnBlock
    @State private var expanded = false
    @Environment(\.morphOpenFileLocation) private var openFileLocation

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.step == rhs.step
    }

    /// Cheap O(1)-best-case check so collapsed step rows never trim or concatenate huge stdout/stderr blobs.
    private func hasOutput(display: CodeStepRowDisplay) -> Bool {
        if step.toolPreview?.isEmpty == false { return true }
        if step.stdout?.hasNonWhitespaceContent == true
            || step.stderr?.hasNonWhitespaceContent == true
            || step.content?.hasNonWhitespaceContent == true {
            return true
        }
        if display.kind == .execute,
           let raw = step.command,
           raw.hasNonWhitespaceContent {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != display.conciseDetail {
                return true
            }
        }
        return false
    }

    /// The full raw command (capped to 1,500 chars when summarized) plus the tail of the step's output,
    /// computed lazily only while `expanded == true`.
    private func expandedOutput(display: CodeStepRowDisplay) -> String {
        var sections: [String] = []
        if display.kind == .execute,
           let raw = step.command,
           raw.hasNonWhitespaceContent {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != display.conciseDetail {
                let capped = trimmed.count > 1_500 ? String(trimmed.prefix(1_500)) + "…" : trimmed
                sections.append("$ \(capped)")
            }
        }
        // Slice tails before joining so multi-megabyte tool outputs never allocate full concatenated copies.
        var tailParts: [String] = []
        for rawPart in [step.stdout, step.stderr, step.content] {
            guard let rawPart, rawPart.hasNonWhitespaceContent else { continue }
            let tailSlice = rawPart.count > 2_400 ? String(rawPart.suffix(2_400)) : rawPart
            let trimmed = tailSlice.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                tailParts.append(trimmed)
            }
        }
        if !tailParts.isEmpty {
            let joined = tailParts.joined(separator: "\n")
            sections.append(joined.count > 2_000 ? String(joined.suffix(2_000)) : joined)
        }
        return sections.joined(separator: "\n\n")
    }

    var body: some View {
        let display = CodeTurnDerivedCache.shared.stepRowDisplay(for: step, languageCode: MorphLocalization.activeCode)
        let detail = display.stepRowDetail.isEmpty && display.serviceName == nil ? display.kind.fallbackDetail : display.stepRowDetail
        let expandable = hasOutput(display: display)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let provider = display.provider {
                    CodeServiceMark(provider: provider)
                        .alignmentGuide(.firstTextBaseline) { $0.height * 0.88 }
                        .padding(.trailing, -4)
                }
                Text(display.stepVerb)
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                if let path = step.filePath, !path.isEmpty, display.provider == nil, let openFileLocation {
                    CodeStepPathButton(detail: detail, path: path) {
                        openFileLocation(path: path)
                    }
                } else if !detail.isEmpty {
                    Text(detail)
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let count = step.toolPreview?.count, count > 1 {
                    Text("\(count)")
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                }
                if display.isRunning {
                    MorphAntigravityDots(dotSize: 1.8, spacing: 1.6)
                } else if display.isFailed {
                    Text(L("Failed"))
                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgTertiary)
                        .fixedSize()
                }
                if expandable {
                    CodeDisclosureChevron(expanded: expanded)
                }
            }
            .contentShape(Rectangle())
            .morphPointerCursor(expandable)
            .onTapGesture {
                guard expandable else { return }
                withAnimation(AnymorphMotion.fast) { expanded.toggle() }
            }
            .accessibilityAddTraits(expandable ? .isButton : [])

            if expanded && expandable {
                if let items = step.toolPreview, !items.isEmpty, !display.isFailed {
                    CodeSourceList(items: items)
                        .padding(.leading, 16)
                } else {
                    Text(expandedOutput(display: display))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary, monospaced: true)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                                .fill(AnymorphColor.bgGrouped)
                        )
                        .transition(.opacity)
                }
            }
        }
    }
}

private struct CodeSourceList: View {
    let items: [CodeToolPreview]
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(items.indices, id: \.self) { index in
                let item = items[index]
                VStack(alignment: .leading, spacing: 3) {
                    if let url = item.sourceURL {
                        Button {
                            openURL(url)
                        } label: {
                            HStack(spacing: 5) {
                                Text(verbatim: item.title)
                                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                                    .lineLimit(1)
                                Text(verbatim: url.host ?? "")
                                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                                    .lineLimit(1)
                                Image(systemName: "arrow.up.right")
                                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.morphPlain)
                        .help(url.absoluteString)
                    } else {
                        Text(verbatim: item.title)
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                            .lineLimit(2)
                    }
                    if let text = item.text, !text.isEmpty {
                        Text(verbatim: text)
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}
private struct CodeStepPathButton: View {
    let detail: String
    let path: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(detail)
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                .underline(hovered)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .buttonStyle(.morphPlain)
        .onHover { isInside in
            if codeTurnIsLiveScrolling() {
                if !isInside && hovered {
                    hovered = false
                }
                return
            }
            if hovered != isInside {
                hovered = isInside
            }
        }
        .help(L("Open %@", path))
    }
}

/// Which steps of a turn a subagent ran: the steps whose parent is an agent step of the same turn.
struct CodeSubagentTree: Sendable {
    /// A run of ordinary steps, or an agent step drawn as its card.
    enum Segment: Identifiable {
        case run([CodeTurnBlock])
        case subagent(CodeTurnBlock)

        var id: String {
            switch self {
            case .run(let steps): return "run-" + (steps.first?.id ?? "")
            case .subagent(let parent): return "agent-" + parent.id
            }
        }
    }

    private let childrenByParent: [String: [CodeTurnBlock]]

    init(items: [CodeWorkItem]) {
        let steps = items.flatMap { item -> [CodeTurnBlock] in
            if case .steps(let steps) = item { return steps }
            return []
        }
        let parentIds = Set(steps.filter(Self.isSubagent).compactMap(\.toolCallId))
        let children = steps.filter { step in
            guard let parentId = step.parentToolCallId else { return false }
            return parentIds.contains(parentId)
        }
        childrenByParent = Dictionary(grouping: children) { $0.parentToolCallId ?? "" }
    }

    /// An agent step: the server marks it agent, or it names the subagent's role.
    static func isSubagent(_ step: CodeTurnBlock) -> Bool {
        step.toolCallId != nil && (step.toolKind == "agent" || step.subagentRole != nil)
    }

    func children(of parent: CodeTurnBlock) -> [CodeTurnBlock] {
        parent.toolCallId.flatMap { childrenByParent[$0] } ?? []
    }

    /// The steps drawn at this level, in order: a subagent's own steps go inside its card.
    func segments(_ steps: [CodeTurnBlock]) -> [Segment] {
        var segments: [Segment] = []
        var run: [CodeTurnBlock] = []
        for step in steps {
            if let parentId = step.parentToolCallId, childrenByParent[parentId] != nil {
                continue
            }
            if Self.isSubagent(step) {
                if !run.isEmpty {
                    segments.append(.run(run))
                    run = []
                }
                segments.append(.subagent(step))
            } else {
                run.append(step)
            }
        }
        if !run.isEmpty {
            segments.append(.run(run))
        }
        return segments
    }
}

struct OpenCodeSubagentTabAction: Equatable, Sendable {
    let scopeKey: String
    private let perform: @MainActor @Sendable (CodeTurnBlock) -> Void

    init(scopeKey: String, perform: @escaping @MainActor @Sendable (CodeTurnBlock) -> Void) {
        self.scopeKey = scopeKey
        self.perform = perform
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.scopeKey == rhs.scopeKey
    }

    @MainActor
    func callAsFunction(_ block: CodeTurnBlock) {
        perform(block)
    }
}

private struct OpenCodeSubagentTabKey: EnvironmentKey {
    static let defaultValue: OpenCodeSubagentTabAction? = nil
}

extension EnvironmentValues {
    /// Opens a delegated subagent card as an independent read-only thread tab in the right inspector panel.
    var openCodeSubagentTab: OpenCodeSubagentTabAction? {
        get { self[OpenCodeSubagentTabKey.self] }
        set { self[OpenCodeSubagentTabKey.self] = newValue }
    }
}

/// A subagent's work as one card in the work log: its role and task, whether it still runs, and its status.
/// When an inspector tab opener is present in the environment, clicking opens the subagent as an independent
/// read-only thread tab in the right panel instead of expanding inline.
struct CodeSubagentCard: View {
    let parent: CodeTurnBlock
    let tree: CodeSubagentTree
    var modelOptions: [CodeModelOption] = []
    @Environment(\.openCodeSubagentTab) private var openSubagentTab
    @State private var expanded = false
    @State private var hoverState = CodeHoverRevealState()

    var body: some View {
        let children = tree.children(of: parent)
        let isRunning = parent.isRunning || parent.subagentStatus == "running" || children.contains(where: \.isRunning)
        let isFailed = parent.isFailed || parent.subagentStatus == "failed" || parent.subagentStatus == "error"
        let summary = parent.subagentSummary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let opensInSideTab = openSubagentTab != nil
        let showTaskLabel = !taskLabel.isEmpty && taskLabel.caseInsensitiveCompare(roleLabel) != .orderedSame
        VStack(alignment: .leading, spacing: 8) {
            Button {
                if let openSubagentTab {
                    openSubagentTab(parent)
                } else {
                    withAnimation(AnymorphMotion.base) { expanded.toggle() }
                }
            } label: {
                HStack(spacing: 8) {
                    Group {
                        if isRunning {
                            MorphAntigravityDots(dotSize: 2.2, spacing: 2.0)
                        } else {
                            Image(systemName: isFailed ? "exclamationmark.circle" : "person.2")
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(AnymorphColor.fgTertiary)
                        }
                    }
                    .frame(width: 14)
                    let role = Text(roleLabel)
                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    let meta = modelEffortSummary
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            role
                            if showTaskLabel {
                                Text(taskLabel)
                                    .anymorphText(.footnote, color: AnymorphColor.fgSecondary)
                            }
                            Spacer(minLength: 6)
                            if let meta {
                                Text(meta + " ·")
                                    .anymorphText(.caption, color: AnymorphColor.fgTertiary)
                            }
                        }
                        .lineLimit(1)

                        VStack(alignment: .leading, spacing: 2) {
                            role.lineLimit(2)
                            if showTaskLabel || meta != nil {
                                HStack(spacing: 6) {
                                    if showTaskLabel {
                                        Text(taskLabel)
                                            .anymorphText(.caption, color: AnymorphColor.fgSecondary)
                                    }
                                    if let meta {
                                        Text(meta)
                                            .anymorphText(.caption, color: AnymorphColor.fgTertiary)
                                    }
                                }
                                .lineLimit(1)
                            }
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    }
                    .multilineTextAlignment(.leading)
                    Text(statusLabel(isRunning: isRunning, isFailed: isFailed, steps: children.count))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                        .lineLimit(1)
                        .layoutPriority(1)
                    if opensInSideTab {
                        CodeSubagentHoverChevron(hoverState: hoverState)
                    } else {
                        CodeDisclosureChevron(expanded: expanded)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
            .onHover { isInside in
                if codeTurnIsLiveScrolling() {
                    if !isInside && hoverState.hovered {
                        hoverState.hovered = false
                    }
                    return
                }
                if hoverState.hovered != isInside {
                    hoverState.hovered = isInside
                }
            }

            if !opensInSideTab, !summary.isEmpty {
                Text(summary)
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                    .lineLimit(expanded ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.leading, 22)
            }

            if !opensInSideTab, expanded, !children.isEmpty {
                CodeScrollableRail(
                    verticalPadding: 2,
                    railInset: 7,
                    anchorBottom: isRunning
                ) {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(tree.segments(children)) { segment in
                            switch segment {
                            case .subagent(let nested):
                                CodeSubagentCard(parent: nested, tree: tree, modelOptions: modelOptions)
                            case .run(let run):
                                ForEach(run) { step in
                                    CodeStepRow(step: step).equatable()
                                }
                            }
                        }
                    }
                }
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background {
            CodeSubagentHoverBackground(hoverState: hoverState)
        }
    }

    private var roleLabel: String {
        let role = parent.subagentRole?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return role.isEmpty ? L("Subagent") : role
    }

    private var taskLabel: String {
        let title = parent.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? parent.stepDetail : title
    }

    private var modelEffortSummary: String? {
        let rawModel = parent.subagentModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rawModel, !rawModel.isEmpty else {
            return parent.subagentEffort?.label
        }
        let name = CodeModelMenu.name(of: rawModel, in: modelOptions)
        if let effort = CodeModelMenu.displayEffort(for: rawModel, explicit: parent.subagentEffort, in: modelOptions) {
            return "\(name) · \(effort.label)"
        }
        return name
    }

    private func statusLabel(isRunning: Bool, isFailed: Bool, steps: Int) -> String {
        let state = isRunning ? L("Running") : (isFailed ? L("Failed") : L("Done"))
        let stepCount = steps == 1 ? L("1 step") : L("%@ steps", steps)
        return steps > 0 ? "\(state) · \(stepCount)" : state
    }
}

private struct CodeSubagentHoverChevron: View {
    let hoverState: CodeHoverRevealState

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(hoverState.hovered ? AnymorphColor.fgSecondary : AnymorphColor.fgTertiary)
            .frame(width: 12, height: 12)
    }
}

private struct CodeSubagentHoverBackground: View {
    let hoverState: CodeHoverRevealState

    var body: some View {
        let hovered = hoverState.hovered
        RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
            .fill(hovered ? AnymorphColor.bgHover : AnymorphColor.bgSubtle)
            .animation(codeTurnIsLiveScrolling() ? nil : AnymorphMotion.fast, value: hovered)
    }
}

/// The logos of the services a turn reached, as Codex marks the plugins
/// it used. The agent's own tools have no logo and show nothing.
private struct CodeProviderMarks: View {
    let providers: [String]

    var body: some View {
        if !providers.isEmpty {
            MorphFlowLayout(spacing: 4, lineSpacing: 4) {
                ForEach(providers, id: \.self) { provider in
                    CodeServiceMark(provider: provider)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }
}

private struct CodeServiceMark: View {
    private static let size: CGFloat = 12
    let provider: String

    var body: some View {
        if let brand = MorphBrand(provider: provider) {
            MorphBrandMark(brand, size: Self.size, color: AnymorphColor.fgTertiary)
                .help(brand.displayName)
                .accessibilityLabel(brand.displayName)
        }
    }
}
/// A step the member decided on, as one line in the work log.
private struct CodeApprovalLine: View {
    let block: CodeTurnBlock

    var body: some View {
        HStack(spacing: 8) {
            CodeApprovalIcon(actionKind: block.actionKind, size: 11, weight: .regular, color: AnymorphColor.fgTertiary)
                .frame(width: 14)
            Text(CodeApprovalStatus.label(block.status))
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                .fixedSize()
            Text(block.title ?? "")
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                .lineLimit(1)
        }
    }
}

/// An answered or skipped Ask/Answer card folded cleanly into the turn's work log.
private struct CodeQuestionLine: View {
    let block: CodeTurnBlock

    private var summary: String {
        if block.status == "declined" {
            return L("Skipped question")
        }
        guard let answers = block.questionAnswers, !answers.isEmpty else {
            return block.title ?? "Answered question"
        }
        let questions = block.questions ?? []
        let rendered: [String] = questions.compactMap { item in
            guard let vals = answers[item.id], !vals.isEmpty else { return nil }
            if item.isSecret == true {
                return "••••••••"
            }
            let labels = vals.map { val -> String in
                if val.hasPrefix("other:") { return String(val.dropFirst(6)) }
                return item.options?.first(where: { $0.value == val })?.label ?? val
            }
            return labels.joined(separator: ", ")
        }
        if !rendered.isEmpty {
            return rendered.joined(separator: " · ")
        }
        if questions.contains(where: { $0.isSecret == true }) {
            return "••••••••"
        }
        return answers.values.flatMap { $0 }.joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(AnymorphColor.fgTertiary)
                .frame(width: 14)
            Text(block.status == "declined" ? L("Skipped") : L("Answered"))
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                .fixedSize()
            Text(summary)
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                .lineLimit(1)
        }
    }
}

/// Renders a `CodeTurnBlock` with `kind == "html_preview"` inline using `MorphInlineHTMLCardView`.
public struct CodeHTMLPreviewBlockView: View, Equatable {
    public let block: CodeTurnBlock

    public init(block: CodeTurnBlock) {
        self.block = block
    }

    public nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.block == rhs.block
    }

    public var body: some View {
        let htmlPayload = (block.html ?? block.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !htmlPayload.isEmpty {
            MorphInlineHTMLCardView(
                html: htmlPayload,
                title: block.previewTitle ?? block.title,
                requestedHeight: block.previewHeight.map { CGFloat($0) }
            )
            .equatable()
        }
    }
}

/// Dedicated monochrome private secret request card for `CodeTurnBlock` with `kind == "secret_request"`.
/// Keeps values masked (`••••••••`) with an optional show/hide eye toggle and never echoes plaintext into history.
public struct CodeSecretRequestCard: View {
    public let block: CodeTurnBlock
    public var onSubmit: ((_ secretValue: String) async -> Bool)?
    public var onDecline: (() async -> Void)?

    @State private var secretDraft = ""
    @State private var isRevealed = false
    @State private var isSubmitting = false
    @State private var localState: LocalState = .none
    @State private var showsReason = false
    @FocusState private var fieldFocused: Bool

    private enum LocalState {
        case none
        case submitted
        case declined
    }

    public init(
        block: CodeTurnBlock,
        onSubmit: ((_ secretValue: String) async -> Bool)? = nil,
        onDecline: (() async -> Void)? = nil
    ) {
        self.block = block
        self.onSubmit = onSubmit
        self.onDecline = onDecline
    }

    private var primaryQuestion: CodeQuestionItem? {
        block.questions?.first
    }

    private var labelText: String {
        let raw = (block.secretLabel ?? block.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? L("Enter Secret Value") : raw
    }

    private var reasonText: String {
        (block.secretReason ?? block.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isResolved: Bool {
        if localState != .none { return true }
        let s = (block.status ?? "").lowercased()
        return s == "answered" || s == "completed" || s == "done" || s == "submitted" || s == "accepted" || s == "declined" || s == "cancelled"
    }

    private var isDeclined: Bool {
        if localState == .declined { return true }
        let s = (block.status ?? "").lowercased()
        return s == "declined" || s == "cancelled"
    }

    private var isBusy: Bool { isSubmitting }
    private var trimmedDraft: String { secretDraft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isEnvKey: Bool { primaryQuestion?.envKey == labelText }

    public var body: some View {
        if isResolved {
            resolvedRequest
        } else {
            AnymorphCard(.chat) {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(AnymorphColor.fgSecondary)
                            Text(labelText)
                                .anymorphText(.callout, weight: .strong, monospaced: isEnvKey)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !reasonText.isEmpty { reason }
                    }
                    secretField
                    actions
                }
                .padding(14)
                .disabled(isBusy)
            }
        }
    }

    private var reason: some View {
        Text(reasonText)
            .anymorphText(.footnote, color: AnymorphColor.fgSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var resolvedRequest: some View {
        if reasonText.isEmpty {
            summary
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    withAnimation(AnymorphMotion.fast) { showsReason.toggle() }
                } label: {
                    summary
                }
                .buttonStyle(.morphPlain)
                .accessibilityValue(showsReason ? L("Expanded") : L("Collapsed"))
                if showsReason { reason.padding(.leading, 22) }
            }
        }
    }

    private var summary: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock")
                .font(.system(size: 11, weight: .medium))
                .frame(width: 14)
                .accessibilityHidden(true)
            Text(labelText)
                .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgSecondary, monospaced: isEnvKey)
                .fixedSize(horizontal: false, vertical: true)
            Text(isDeclined ? L("Skipped") : L("Submitted"))
                .anymorphText(.footnote, color: AnymorphColor.fgTertiary)
                .fixedSize()
            if !reasonText.isEmpty {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .medium))
                    .rotationEffect(.degrees(showsReason ? 90 : 0))
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(AnymorphColor.fgTertiary)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private var secretField: some View {
        HStack(spacing: 8) {
            Group {
                if isRevealed {
                    TextField(L("Enter secret value"), text: $secretDraft)
                } else {
                    SecureField(L("Enter secret value"), text: $secretDraft)
                }
            }
            .textFieldStyle(.plain)
            .font(AnymorphFonts.font(.callout, weight: .base, monospaced: true))
            .foregroundStyle(AnymorphColor.fgPrimary)
            .autocorrectionDisabled()
            .focused($fieldFocused)
            .accessibilityLabel(labelText)

            Button { isRevealed.toggle() } label: {
                Image(systemName: isRevealed ? "eye.slash" : "eye")
            }
            .anymorphButton(size: .md, appearance: .ghost, iconOnly: true)
            .help(isRevealed ? L("Hide Value") : L("Show Value"))
            .accessibilityLabel(isRevealed ? L("Hide Value") : L("Show Value"))
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(minHeight: 36)
        .background(AnymorphColor.bgBase, in: RoundedRectangle(cornerRadius: AnymorphRadius.md))
        .overlay {
            RoundedRectangle(cornerRadius: AnymorphRadius.md)
                .strokeBorder(fieldFocused ? AnymorphColor.strokeStrong : AnymorphColor.strokeBase, lineWidth: 1)
        }
        .morphMacFocusPreserveRegion()
    }

    @ViewBuilder private var actions: some View {
        manualActions.frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder private var skipButton: some View {
        if let onDecline {
            Button(L("Skip")) {
                guard !isBusy else { return }
                isSubmitting = true
                Task {
                    await onDecline()
                    finish(.declined)
                    isSubmitting = false
                }
            }
            .morphPill(.plain)
        }
    }

    @ViewBuilder private var manualActions: some View {
        if onSubmit == nil && onDecline == nil {
            Text(L("Entered values are never saved as plain text in the thread history."))
                .anymorphText(.caption, color: AnymorphColor.fgTertiary)
        } else {
            HStack(spacing: 8) {
                skipButton
                if let onSubmit {
                    Button {
                        let value = trimmedDraft
                        guard !isBusy, !value.isEmpty else { return }
                        isSubmitting = true
                        Task {
                            if await onSubmit(value) { finish(.submitted) }
                            isSubmitting = false
                        }
                    } label: {
                        Text(L("Submit Securely"))
                            .foregroundStyle(trimmedDraft.isEmpty || isBusy ? AnymorphColor.fgTertiary : AnymorphColor.fgInverse)
                    }
                    .morphPill(.primary)
                    .disabled(trimmedDraft.isEmpty)
                }
            }
        }
    }

    private func finish(_ state: LocalState) {
        secretDraft = ""
        isRevealed = false
        localState = state
    }
}

/// Interactive Ask/Answer card for agent-raised questions (`agy acp` elicitation & `codex` requestUserInput).
/// Strictly follows the monochrome Anymorph design system (`AnymorphCard`, `MorphPillButtonStyle`).
struct CodeQuestionCard: View {
    let question: CodeUserQuestion
    let onSubmit: (_ action: String, _ answers: [String: [String]]) -> Void
    let onSubmitAsync: ((_ action: String, _ answers: [String: [String]], _ attachments: [CodeQuestionAttachment]) async -> Bool)?

    @State private var selections: [String: Set<String>] = [:]
    @State private var otherText: [String: String] = [:]
    @State private var isSubmitting = false
    @State private var attachments: [CodeQuestionAttachment] = []
    @State private var attachmentError: String? = nil
    @FocusState private var isOtherFieldFocused: Bool

    init(
        question: CodeUserQuestion,
        onSubmit: @escaping (_ action: String, _ answers: [String: [String]]) -> Void
    ) {
        self.question = question
        self.onSubmit = onSubmit
        self.onSubmitAsync = nil
    }

    init(
        question: CodeUserQuestion,
        onSubmitAsync: @escaping (_ action: String, _ answers: [String: [String]], _ attachments: [CodeQuestionAttachment]) async -> Bool
    ) {
        self.question = question
        self.onSubmit = { _, _ in }
        self.onSubmitAsync = onSubmitAsync
    }

    private var canSubmit: Bool {
        guard !isSubmitting else { return false }
        if !attachments.isEmpty { return true }
        return question.questions.contains { item in
            let picked = selections[item.id] ?? []
            let typed = (otherText[item.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return !picked.isEmpty || !typed.isEmpty
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "questionmark.circle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgPrimary)
                Text(question.title?.isEmpty == false ? question.title! : L("Input Needed"))
                    .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
                Spacer(minLength: 8)
                Text(L("Questions: %@", question.questions.count))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
            }

            if let msg = question.message?.trimmingCharacters(in: .whitespacesAndNewlines),
               !msg.isEmpty,
               msg != "The agent has a question." {
                // Markdown so a command in backticks reads as code, and selectable so it can be copied out.
                MorphMarkdownText(
                    msg,
                    scale: .footnote,
                    preserveLineBreaks: true,
                    defaultColor: AnymorphColor.fgSecondary,
                    selectableText: true
                )
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            ForEach(Array(question.questions.enumerated()), id: \.element.id) { idx, item in
                VStack(alignment: .leading, spacing: 8) {
                    if idx > 0 {
                        AnymorphDivider()
                            .padding(.vertical, 2)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if let header = item.header?.trimmingCharacters(in: .whitespacesAndNewlines), !header.isEmpty {
                            AnymorphBadge(header)
                        }
                        MorphInlineMarkdownText(item.question, scale: .callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let options = item.options, !options.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(options.enumerated()), id: \.offset) { optIdx, opt in
                                let isSelected = (selections[item.id] ?? []).contains(opt.value)
                                optionRow(item: item, option: opt, questionIndex: idx, optionIndex: optIdx, isSelected: isSelected)
                            }
                        }
                    }

                    if item.allowOther == true || (item.options?.isEmpty ?? true) {
                        let binding = Binding<String>(
                            get: { otherText[item.id] ?? "" },
                            set: { otherText[item.id] = $0 }
                        )
                        AnymorphTextField(
                            (item.options?.isEmpty ?? true) ? L("Enter your answer…") : L("Type another answer…"),
                            text: binding,
                            appearance: .outlined,
                            isSecure: item.isSecret == true
                        )
                        .focused($isOtherFieldFocused)
                    }
                }
            }

            MorphQuestionAttachmentStrip(attachments: $attachments, errorMessage: $attachmentError)
                .disabled(isSubmitting)

            HStack(spacing: 8) {
                declineButton
                Spacer()
                submitButton
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.xxxl, style: .continuous)
                .fill(AnymorphColor.bgCard)
                .overlay(
                    RoundedRectangle(cornerRadius: AnymorphRadius.xxxl, style: .continuous)
                        .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
                )
        )
        .onChange(of: question.id) { _, _ in
            attachments = []
            attachmentError = nil
        }
    }

    @ViewBuilder
    private func optionRow(
        item: CodeQuestionItem,
        option opt: CodeQuestionOption,
        questionIndex: Int,
        optionIndex: Int,
        isSelected: Bool
    ) -> some View {
        let btn = Button {
            toggleOption(item: item, value: opt.value)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Text("\(optionIndex + 1)")
                    .anymorphText(
                        .caption,
                        weight: .emphasis,
                        color: isSelected ? AnymorphColor.fgInverse : AnymorphColor.fgTertiary,
                        tabular: true
                    )
                    .frame(width: 20, height: 20)
                    .background(
                        RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                            .fill(isSelected ? AnymorphColor.bgInverse : AnymorphColor.bgSurface)
                    )
                VStack(alignment: .leading, spacing: 2) {
                    // Held at the selected weight so choosing an option never rewraps its label.
                    ZStack(alignment: .topLeading) {
                        MorphInlineMarkdownText(opt.label, scale: .callout, weight: .strong)
                            .hidden()
                        MorphInlineMarkdownText(opt.label, scale: .callout, weight: isSelected ? .strong : .base, color: AnymorphColor.fgPrimary)
                    }
                    .multilineTextAlignment(.leading)
                    if let desc = opt.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                        MorphInlineMarkdownText(desc, scale: .caption, weight: .base, color: AnymorphColor.fgTertiary)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer(minLength: 4)
                if isSelected {
                    MorphLucideIcon(.check, size: 13)
                        .foregroundStyle(AnymorphColor.fgPrimary)
                        .padding(.top, 3)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                    .fill(isSelected ? AnymorphColor.bgSelected : AnymorphColor.bgSubtle)
                    .overlay(
                        RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                            .strokeBorder(isSelected ? AnymorphColor.strokeStrong : AnymorphColor.strokeLight, lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.morphPlain)

        if questionIndex == 0 && optionIndex < 9 && !isOtherFieldFocused {
            btn.keyboardShortcut(KeyEquivalent(Character("\(optionIndex + 1)")), modifiers: [])
        } else {
            btn
        }
    }

    @ViewBuilder
    private var declineButton: some View {
        let btn = Button(L("Skip")) {
            submitAction("decline", answers: [:])
        }
        .morphPill(.plain)
        .disabled(isSubmitting)
        btn.keyboardShortcut(.escape, modifiers: [])
    }

    @ViewBuilder
    private var submitButton: some View {
        let btn = Button {
            guard canSubmit else { return }
            submitAction("accept", answers: buildAnswers(), attachments: attachments)
        } label: {
            if isSubmitting {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(L("Sending…"))
                }
            } else {
                Text(L("Send Answer"))
            }
        }
        .morphPill(.primary)
        .disabled(!canSubmit)
        btn.keyboardShortcut(.return, modifiers: .command)
    }

    private func submitAction(_ action: String, answers: [String: [String]], attachments: [CodeQuestionAttachment] = []) {
        guard !isSubmitting else { return }
        isSubmitting = true
        if let onSubmitAsync {
            Task { @MainActor in
                let ok = await onSubmitAsync(action, answers, attachments)
                if !ok {
                    isSubmitting = false
                }
            }
        } else {
            onSubmit(action, answers)
            // Prevent permanent lockout if the async caller fails and leaves the card on screen.
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3.5))
                isSubmitting = false
            }
        }
    }

    private func toggleOption(item: CodeQuestionItem, value: String) {
        var current = selections[item.id] ?? []
        if item.multiSelect == true {
            if current.contains(value) {
                current.remove(value)
            } else {
                current.insert(value)
            }
        } else {
            current = current.contains(value) ? [] : [value]
        }
        selections[item.id] = current
    }

    private func buildAnswers() -> [String: [String]] {
        var out: [String: [String]] = [:]
        for item in question.questions {
            var vals: [String] = []
            let picked = selections[item.id] ?? []
            if let opts = item.options {
                for opt in opts where picked.contains(opt.value) {
                    vals.append(opt.value)
                }
            }
            let typed = (otherText[item.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !typed.isEmpty {
                vals.append((item.options?.isEmpty ?? true) ? typed : "other:\(typed)")
            }
            if !vals.isEmpty {
                out[item.id] = vals
            }
        }
        return out
    }
}

/// The mark in front of an approval: the logo of the service the action reaches (a GitHub pull request, a Linear
/// issue, a KakaoTalk message), a clock for a scheduled task, or a shield for the actions Morph runs on the member's
/// Mac.
struct CodeApprovalIcon: View {
    let actionKind: String?
    let size: CGFloat
    let weight: Font.Weight
    let color: Color

    var body: some View {
        if let brand = Self.brand(for: actionKind) {
            MorphBrandMark(brand, size: size + 1, color: color)
        } else {
            Image(systemName: Self.symbol(for: actionKind))
                .font(.system(size: size, weight: weight))
                .foregroundStyle(color)
        }
    }

    static func brand(for actionKind: String?) -> MorphBrand? {
        switch actionKind {
        case "open_git_pr", "merge_git_pr", "push_git_branch": return .github
        case "update_linear_issue": return .linear
        case "local_kakao_send": return .kakaotalk
        default: return nil
        }
    }

    static func symbol(for actionKind: String?) -> String {
        switch actionKind {
        case "schedule_task": return "clock"
        case "plan_approval": return "list.bullet.clipboard"
        default: return "checkmark.shield"
        }
    }
}

// MARK: - Plan approval

/// What the member chose on a plan approval card.
enum CodePlanDecision: Equatable {
    /// Approve the plan and implement it in this access mode, optionally from a compacted, fresh context.
    case implement(accessMode: CodeAccessMode, clearContext: Bool)
    /// Send the plan back with what to change.
    case revise(String)
}

/// A plan the agent wrote in Plan mode, waiting for the member, as Claude's ExitPlanMode asks: the plan in full
/// Markdown, then 구현 시작 under default permissions, Full access or a fresh context, or a revision request.
struct CodePlanApprovalCard: View {
    let approval: CodeApproval
    var imageLoader: ((String) async -> Data?)? = nil
    let onDecide: (CodePlanDecision) -> Void

    @State private var isRevising = false
    @State private var isSubmitting = false

    private var plan: String {
        let content = approval.planContent?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !content.isEmpty { return content }
        let summary = approval.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return summary.isEmpty ? approval.payload : summary
    }

    private var isPending: Bool { approval.status == "pending" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            planPreview
            if isPending {
                actions
                if isRevising {
                    CodePlanRevisionField(isSubmitting: isSubmitting) { reason in
                        decide(.revise(reason))
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            } else if let reason = approval.decisionReason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
                Text(reason)
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous)
                .fill(AnymorphColor.bgCard)
                .overlay(
                    RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous)
                        .strokeBorder(AnymorphColor.strokeLight, lineWidth: 1)
                )
        )
        .animation(AnymorphMotion.fast, value: isRevising)
    }

    /// The same head as a command's approval card: the plan mark, the title and where the decision stands.
    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            CodeApprovalIcon(actionKind: "plan_approval", size: 13, weight: .semibold, color: AnymorphColor.fgPrimary)
            Text(approval.title.isEmpty ? L("Implementation Plan") : approval.title)
                .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            AnymorphBadge(Self.statusLabel(approval))
        }
    }

    /// The plan in a quiet inset well that scrolls past 360 points, so long plans keep the actions in reach.
    private var planPreview: some View {
        CodeBoundedScrollWell(maxHeight: 360) {
            MorphMarkdownText(plan, scale: .callout, preserveLineBreaks: false, imageLoader: imageLoader, selectableText: true)
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
        }
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                implementButtons
                Spacer(minLength: 8)
                reviseToggle
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    primaryButton
                    reviseToggle
                }
                HStack(spacing: 8) {
                    fullAccessButton
                    freshContextButton
                }
            }
        }
        .disabled(isSubmitting)
    }

    @ViewBuilder
    private var implementButtons: some View {
        primaryButton
        fullAccessButton
        freshContextButton
    }

    private var primaryButton: some View {
        Button(L("Start implementing")) {
            decide(.implement(accessMode: .defaultPermissions, clearContext: false))
        }
        .anymorphButton(size: .md, appearance: .solid)
        .help(L("Approves the plan and implements with default permissions. Risky actions will ask for approval each time."))
    }

    private var fullAccessButton: some View {
        Button {
            decide(.implement(accessMode: .fullAccess, clearContext: false))
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "bolt")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(AnymorphColor.accessFull)
                Text(L("Implement with Full Access"))
            }
        }
        .anymorphButton(size: .md, appearance: .secondary)
        .help(L("Approves the plan and runs workspace actions without asking."))
    }

    private var freshContextButton: some View {
        Button(L("Implement in New Context")) {
            decide(.implement(accessMode: .defaultPermissions, clearContext: true))
        }
        .anymorphButton(size: .md, appearance: .secondary)
        .help(L("Compacts the thread into a fresh context containing only the plan before implementing."))
    }

    private var reviseToggle: some View {
        Button(isRevising ? L("Close Revision") : L("Request Plan Changes")) {
            isRevising.toggle()
        }
        .anymorphButton(size: .md, appearance: .ghost)
    }

    private func decide(_ decision: CodePlanDecision) {
        guard !isSubmitting else { return }
        isSubmitting = true
        onDecide(decision)
        // A failed decision leaves the plan pending; the buttons come back once the request has had its time.
        Task {
            try? await Task.sleep(for: .seconds(4))
            isSubmitting = false
        }
    }

    static func statusLabel(_ approval: CodeApproval) -> String {
        switch approval.status {
        case "denied":
            return L("Changes requested")
        case "allow_once", "allow_thread", "approved":
            if approval.clearContext == true { return L("Implement in New Context") }
            return approval.targetAccessMode == .fullAccess ? L("Implement with Full Access") : L("Implementation Approved")
        default:
            return CodeApprovalStatus.label(approval.status)
        }
    }
}

/// Isolated revision input for `CodePlanApprovalCard` so typing never re-evaluates the plan Markdown preview,
/// backed by native text views instead of SwiftUI `TextField(..., axis: .vertical)`.
private struct CodePlanRevisionField: View {
    let isSubmitting: Bool
    let onSend: (String) -> Void
    @State private var revisionDraft = ""
    @State private var isRevisionFocused = false

    var body: some View {
        let canSend = revisionDraft.hasNonWhitespaceContent && !isSubmitting
        HStack(alignment: .bottom, spacing: 8) {
            MorphComposerTextInput(
                text: $revisionDraft,
                placeholder: L("Describe what you'd like to change in the plan"),
                isFocused: $isRevisionFocused,
                maxLines: 6,
                minHeight: 20,
                keys: MorphComposerKeyHandlers(
                    submit: { if canSend { send() } }
                )
            )
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                    .fill(AnymorphColor.bgSubtle)
            )
            Button(L("Send revision"), action: send)
                .anymorphButton(size: .md, appearance: .solid)
                .disabled(!canSend)
        }
        .onAppear { isRevisionFocused = true }
    }

    private func send() {
        let reason = revisionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty else { return }
        onSend(reason)
    }
}

/// An approval's state in words, for approval cards and the work log.
enum CodeApprovalStatus {
    static func label(_ status: String?) -> String {
        switch status {
        case "allow_once": return L("Allowed")
        case "allow_thread": return L("Allowed in thread")
        case "denied": return L("Denied")
        default: return L("Pending approval")
        }
    }
}

/// A message the member sent into the turn while it ran, as a request where it arrived in the work.
private struct CodeUserInputLine: View {
    let block: CodeTurnBlock

    var body: some View {
        CodeRequestBubble(text: block.content ?? "")
            .frame(maxWidth: 660, alignment: .trailing)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 60)
    }
}

/// A request's text on the surface every request in a conversation uses.
/// Keeps `ScrollView` mounted unconditionally so crossing `maxHeight` never recreates expensive Markdown/code subtrees.
struct CodeBoundedScrollWell<Content: View>: View {
    let maxHeight: CGFloat
    var horizontalScroll: Bool = false
    @ViewBuilder let content: Content
    @State private var contentHeight: CGFloat = 0

    private var isOverflowing: Bool {
        contentHeight > maxHeight
    }

    var body: some View {
        let needsScroll = isOverflowing || horizontalScroll
        let axes: Axis.Set = horizontalScroll ? [.vertical, .horizontal] : .vertical
        ScrollView(axes, showsIndicators: needsScroll) {
            measuredContent
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .scrollDisabled(!needsScroll)
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: isOverflowing ? maxHeight : nil, alignment: .topLeading)
        .frame(height: isOverflowing ? maxHeight : nil)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                .fill(AnymorphColor.bgSubtle)
        )
        .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
    }

    private var measuredContent: some View {
        content
            .onGeometryChange(for: CGFloat.self) { proxy in
                ceil(proxy.size.height)
            } action: { newHeight in
                if abs(newHeight - contentHeight) > 0.5 {
                    contentHeight = newHeight
                }
            }
    }
}

struct CodeRequestBubble: View, Equatable {
    let text: String
    var findRanges: [CodeFindRange] = []
    var findFocusToken: Int = 0
    var findAlwaysCenter: Bool = true
    var collapsible: Bool = true

    @State private var expanded = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text
            && lhs.findRanges == rhs.findRanges
            && lhs.findFocusToken == rhs.findFocusToken
            && lhs.findAlwaysCenter == rhs.findAlwaysCenter
            && lhs.collapsible == rhs.collapsible
    }

    var body: some View {
        let summary = collapsible ? LongTextPreview.summarize(text, maxLines: 14, maxCharacters: 1_200) : nil
        let isTruncated = summary?.isTruncated == true
        let previewUTF16Length = summary?.previewText.utf16.count ?? 0
        let forceExpandForFind = isTruncated && findRanges.contains { findRange in
            findRange.isActive && findRange.range.upperBound > previewUTF16Length
        }
        let showFull = !isTruncated || expanded || forceExpandForFind
        let displayedText = showFull ? text : (summary?.previewText ?? text)
        let displayedRanges: [CodeFindRange] = {
            guard !findRanges.isEmpty else { return [] }
            if showFull { return findRanges }
            return findRanges.filter { $0.range.upperBound <= previewUTF16Length }
        }()
        let needsBoundedScroll = showFull && (
            (summary?.totalLines ?? 0) > 80 || (summary?.totalCharacters ?? 0) > 8_000
        )

        VStack(alignment: .leading, spacing: 6) {
            let textView = Group {
                if displayedRanges.isEmpty {
                    Text(displayedText)
                } else {
                    Text(MorphFindTextHighlight.highlighted(displayedText, ranges: displayedRanges))
                }
            }
            .anymorphText(.reading, weight: .base, color: AnymorphColor.fgPrimary)
            .lineSpacing(2)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)

            if needsBoundedScroll {
                ScrollView(.vertical, showsIndicators: true) {
                    textView
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 480)
            } else {
                textView
            }

            if isTruncated {
                Button {
                    withAnimation(AnymorphMotion.fast) { expanded.toggle() }
                } label: {
                    Text(showFull ? L("Collapse") : L("Show More__v2"))
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                }
                .buttonStyle(.morphPlain)
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 10)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: AnymorphRadius.round, style: .continuous)
                    .fill(AnymorphColor.bgGrouped)
                if findRanges.contains(where: \.isActive), findFocusToken > 0 {
                    MorphFindScrollProbe(focusToken: findFocusToken, alwaysCenter: findAlwaysCenter)
                }
            }
        }
    }
}

/// A note the model wrote on its way to the answer: the same Markdown, size and block rhythm as the final answer,
/// in a dimmer ink. The last note of a turn becomes its answer, so finishing only brightens the ink and nothing
/// reflows. While a note streams, its unfinished last line drops raw markers (`**`, a lone `#`, a table header
/// waiting for its separator) so it never shows syntax that turns into formatting a moment later.
private struct CodeNoteText: View, Equatable {
    let text: String
    var isStreaming = false
    var streamingState: CodeLiveStreamingTextState? = nil
    var messageId: String? = nil
    var blockId: String? = nil
    var quoteJumpTarget: CodeMessageQuoteJumpTarget? = nil
    var imageLoader: ((String) async -> Data?)? = nil
    var onTapImage: ((String, Data) -> Void)? = nil
    var onTapImageSource: ((String, Data, String?, String?) -> Void)? = nil
    private let hasImageLoader: Bool

    init(
        text: String,
        isStreaming: Bool = false,
        streamingState: CodeLiveStreamingTextState? = nil,
        messageId: String? = nil,
        blockId: String? = nil,
        quoteJumpTarget: CodeMessageQuoteJumpTarget? = nil,
        imageLoader: ((String) async -> Data?)? = nil,
        onTapImage: ((String, Data) -> Void)? = nil,
        onTapImageSource: ((String, Data, String?, String?) -> Void)? = nil
    ) {
        self.text = text
        self.isStreaming = isStreaming
        self.streamingState = streamingState
        self.messageId = messageId
        self.blockId = blockId
        self.quoteJumpTarget = quoteJumpTarget
        self.imageLoader = imageLoader
        self.onTapImage = onTapImage
        self.onTapImageSource = onTapImageSource
        self.hasImageLoader = imageLoader != nil
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        if lhs.isStreaming || rhs.isStreaming {
            if lhs.streamingState != nil || rhs.streamingState != nil {
                return lhs.isStreaming == rhs.isStreaming
                    && lhs.streamingState == rhs.streamingState
                    && lhs.hasImageLoader == rhs.hasImageLoader
            }
        }
        return lhs.text == rhs.text
            && lhs.isStreaming == rhs.isStreaming
            && lhs.messageId == rhs.messageId
            && lhs.blockId == rhs.blockId
            && lhs.quoteJumpTarget == rhs.quoteJumpTarget
            && lhs.hasImageLoader == rhs.hasImageLoader
    }

    /// Brings the answer's reading ink (0.82 to 0.88 alpha) down to about the secondary ink (0.72).
    private static let noteOpacity = 0.84

    var body: some View {
        let noteImageSourceTap: ((String, Data, String) -> Void)? = onTapImageSource.map { handler in
            let currentBlockId = blockId
            return { title, data, source in
                handler(title, data, source, currentBlockId)
            }
        }
        Group {
            if isStreaming {
                if let streamingState {
                    if streamingState.stableBlocks.isEmpty {
                        MorphMarkdownText(
                            streamingState.stabilizedLiveTail,
                            scale: .reading,
                            preserveLineBreaks: false,
                            cacheParse: false,
                            imageLoader: imageLoader,
                            onTapImage: onTapImage,
                            onTapImageSource: noteImageSourceTap
                        )
                    } else {
                        VStack(alignment: .leading, spacing: 13) {
                            ForEach(streamingState.stableBlocks) { stableBlock in
                                MorphMarkdownText(
                                    stableBlock.markdown,
                                    scale: .reading,
                                    preserveLineBreaks: false,
                                    cacheParse: true,
                                    imageLoader: imageLoader,
                                    onTapImage: onTapImage,
                                    onTapImageSource: noteImageSourceTap
                                )
                                .equatable()
                            }
                            if !streamingState.stabilizedLiveTail.isEmpty {
                                MorphMarkdownText(
                                    streamingState.stabilizedLiveTail,
                                    scale: .reading,
                                    preserveLineBreaks: false,
                                    cacheParse: false,
                                    imageLoader: imageLoader,
                                    onTapImage: onTapImage,
                                    onTapImageSource: noteImageSourceTap
                                )
                            }
                        }
                    }
                } else {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let parts = MorphStreamingMarkdown.splitStablePrefix(trimmed)
                    if parts.stable.isEmpty {
                        MorphMarkdownText(
                            MorphStreamingMarkdown.stabilize(parts.liveTail),
                            scale: .reading,
                            preserveLineBreaks: false,
                            cacheParse: false,
                            imageLoader: imageLoader,
                            onTapImage: onTapImage,
                            onTapImageSource: noteImageSourceTap
                        )
                    } else {
                        VStack(alignment: .leading, spacing: 13) {
                            MorphMarkdownText(
                                parts.stable,
                                scale: .reading,
                                preserveLineBreaks: false,
                                cacheParse: true,
                                imageLoader: imageLoader,
                                onTapImage: onTapImage,
                                onTapImageSource: noteImageSourceTap
                            )
                            .equatable()
                            let stabilizedTail = MorphStreamingMarkdown.stabilize(parts.liveTail)
                            if !stabilizedTail.isEmpty {
                                MorphMarkdownText(
                                    stabilizedTail,
                                    scale: .reading,
                                    preserveLineBreaks: false,
                                    cacheParse: false,
                                    imageLoader: imageLoader,
                                    onTapImage: onTapImage,
                                    onTapImageSource: noteImageSourceTap
                                )
                            }
                        }
                    }
                }
            } else {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                // A finished note selects across its paragraphs and list items like the answer; a streaming one
                // keeps the SwiftUI blocks that redraw only its live tail.
                MorphMarkdownText(
                    trimmed,
                    scale: .reading,
                    preserveLineBreaks: false,
                    cacheParse: true,
                    imageLoader: imageLoader,
                    onTapImage: onTapImage,
                    onTapImageSource: noteImageSourceTap,
                    selectableText: true,
                    findMessageId: (messageId != nil && blockId != nil) ? "\(messageId!):note:\(blockId!)" : nil,
                    quoteJumpContainer: blockId.map { .note(blockId: $0) } ?? .answer,
                    quoteJumpTarget: quoteJumpTarget
                )
                .equatable()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(Self.noteOpacity)
    }
}

/// The small chevron after a disclosure row's label, pointing down while the row is open.
struct CodeDisclosureChevron: View {
    let expanded: Bool

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 8, weight: .semibold))
            .foregroundStyle(AnymorphColor.fgQuaternary)
            .rotationEffect(.degrees(expanded ? 90 : 0))
    }
}

