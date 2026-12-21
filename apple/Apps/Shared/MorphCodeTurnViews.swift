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

    var body: some View {
        let subagents = CodeSubagentTree(items: items)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(items) { item in
                switch item {
                case .note(let block):
                    CodeNoteText(text: block.content ?? "")
                        .equatable()
                case .thinking:
                    EmptyView()
                case .steps(let steps):
                    ForEach(subagents.segments(steps)) { segment in
                        switch segment {
                        case .subagent(let parent):
                            CodeSubagentCard(parent: parent, tree: subagents)
                        case .run(let run):
                            if flattenSteps {
                                ForEach(run) { step in
                                    CodeStepRow(step: step)
                                }
                            } else {
                                CodeStepGroupRow(steps: run)
                            }
                        }
                    }
                case .approval(let block):
                    CodeApprovalLine(block: block)
                case .question(let block):
                    CodeQuestionLine(block: block)
                case .userInput(let block):
                    CodeUserInputLine(block: block)
                case .compaction, .modelSwitch:
                    EmptyView()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Quiet centered hairline divider marking where context was compacted (matching Codex, Claude Code, and
/// Clean document-flow turn presentation. Never dumps internal fallback summaries or revert icons into the chat stream.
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
/// an answer. On a Mac they show while the pointer is over the content, or all the time when alwaysVisible is set, and
/// keep their room when hidden so nothing moves. A phone shows them when showsOnTouch is set, and otherwise reaches
/// them by holding the content.
struct CodeHoverActions<Content: View, Actions: View>: View {
    var alignment: HorizontalAlignment = .trailing
    /// Keeps the actions in view without the pointer, as Codex does under the latest answer.
    var alwaysVisible = false
    var showsOnTouch = false
    let content: Content
    let actions: Actions

    init(
        alignment: HorizontalAlignment = .trailing,
        alwaysVisible: Bool = false,
        showsOnTouch: Bool = false,
        @ViewBuilder content: () -> Content,
        @ViewBuilder actions: () -> Actions
    ) {
        self.alignment = alignment
        self.alwaysVisible = alwaysVisible
        self.showsOnTouch = showsOnTouch
        self.content = content()
        self.actions = actions()
    }

    var body: some View {
        #if os(macOS)
        if alwaysVisible {
            VStack(alignment: alignment, spacing: 4) {
                content
                HStack(spacing: 2) {
                    actions
                }
            }
        } else {
            CodeHoverRevealContainer(alignment: alignment, content: content, actions: actions)
        }
        #else
        VStack(alignment: alignment, spacing: 4) {
            content
            if showsOnTouch {
                HStack(spacing: 2) {
                    actions
                }
            }
        }
        #endif
    }
}

#if os(macOS)
/// Isolates `@State hovered` for non-alwaysVisible turns so pointer movement only fades the action strip without
/// re-invoking the parent's row builder closures.
private struct CodeHoverRevealContainer<Content: View, Actions: View>: View {
    let alignment: HorizontalAlignment
    let content: Content
    let actions: Actions
    @State private var hovered = false

    var body: some View {
        VStack(alignment: alignment, spacing: 4) {
            content
            HStack(spacing: 2) {
                actions
            }
            .opacity(hovered ? 1 : 0)
            .allowsHitTesting(hovered)
            .animation(AnymorphMotion.fast, value: hovered)
        }
        .contentShape(Rectangle())
        .onHover { isInside in
            if hovered != isInside {
                hovered = isInside
            }
        }
    }
}
#endif

/// Codex-style completed work header above an answer:
/// - Simple replies (no tools/approvals/questions): quiet muted "Worked for 7s" with no raw thinking dump.
/// - Coding turns with real actions: "Worked for 14s · Read 3 files · Ran 1 command >" opening a single clean rail.
struct CodeWorkedRow: View, Equatable {
    let seconds: Int?
    let items: [CodeWorkItem]
    @State private var expanded = false
    @State private var hovered = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.seconds == rhs.seconds && lhs.items == rhs.items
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

    private static func summaryTitle(seconds: Int?, allSteps: [CodeTurnBlock]) -> String {
        if let seconds, seconds > 0 {
            return L("Worked for %@", CodeTurnSummary.durationLabel(seconds: seconds))
        }
        if !allSteps.isEmpty {
            return CodeTurnSummary.groupedSummary(allSteps)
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
            let steps = Self.collectSteps(from: visible)
            let title = Self.summaryTitle(seconds: seconds, allSteps: steps)
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(AnymorphMotion.base) { expanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Text(title)
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                            .lineLimit(1)
                        CodeProviderMarks(providers: CodeTurnSummary.providers(steps))
                        CodeDisclosureChevron(expanded: expanded)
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
                    if hovered != isInside {
                        hovered = isInside
                    }
                }

                if expanded {
                    CodeScrollableRail(verticalPadding: 2, railInset: 6) {
                        CodeWorkLogView(items: visible, flattenSteps: false)
                    }
                    .transition(.opacity)
                }
            }
        }
    }
}

/// Chronological live progress feed shown while a turn runs (Codex-style): intermediate commentary notes stay
/// visible while each consecutive run of tool steps collapses into one compact expandable summary line
/// (`CodeStepGroupRow`), avoiding a noisy per-tool dump. Once the turn finishes, everything folds into
/// `CodeWorkedRow`.
private struct CodeLiveWorkFeedView<UserInput: View>: View {
    let items: [CodeWorkItem]
    /// The text block still being written, drawn without the raw markers of its unfinished last line.
    var streamingBlockId: String?
    @ViewBuilder let userInput: (CodeTurnBlock) -> UserInput

    var body: some View {
        let subagents = CodeSubagentTree(items: items)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(items) { item in
                switch item {
                case .note(let block):
                    CodeNoteText(text: block.content ?? "", isStreaming: block.id == streamingBlockId)
                        .equatable()
                case .thinking:
                    EmptyView()
                case .steps(let steps):
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(subagents.segments(steps)) { segment in
                            switch segment {
                            case .subagent(let parent):
                                CodeSubagentCard(parent: parent, tree: subagents)
                            case .run(let run):
                                CodeStepGroupRow(steps: run)
                            }
                        }
                    }
                case .approval(let block):
                    CodeApprovalLine(block: block)
                case .question(let block):
                    CodeQuestionLine(block: block)
                case .userInput(let block):
                    userInput(block)
                        .morphSubmitRise(distance: 14, initialScale: 1.0)
                case .compaction, .modelSwitch:
                    EmptyView()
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
    let onStop: () -> Void
    var onSubmitSecret: ((CodeTurnBlock, String) async -> Bool)? = nil
    var onDeclineSecret: ((CodeTurnBlock) async -> Void)? = nil
    var macSyncLabelForSecret: ((CodeTurnBlock) -> String?)? = nil
    var onSyncSecretFromMac: ((CodeTurnBlock) async -> String?)? = nil
    /// A message the member sent into the turn, with its images.
    @ViewBuilder let userInput: (CodeTurnBlock) -> UserInput
    @ViewBuilder let approvalCard: (CodeApproval) -> ApprovalCard
    @ViewBuilder let questionCard: (CodeUserQuestion) -> QuestionCard
    @State private var showWorkLog = true
    @State private var hoveredStatus = false

    var body: some View {
        let layout = CodeTurnSummary.liveLayout(run.entries)
        let compactions = run.entries.filter { $0.kind == "compaction" && !$0.isRunning }
        let hasLiveFeed = !layout.feedItems.isEmpty
        let needsAttentionStatus = run.isCancelling
            || run.approval != nil
            || run.question != nil
            || layout.hasPendingSecret
            || layout.hasRunningPreview
        // Keep the shimmer status footer anchored throughout tool execution and reasoning so it never blinks off
        // while tools run; omit it only while prose text streams (where writing dots sit underneath instead) unless
        // an approval/question/cancel needs attention.
        let showsStatusFooter = layout.showsStatusFooter(needsAttention: needsAttentionStatus)

        // The turn, then the row the finished answer's actions take, spaced as CodeHoverActions spaces them.
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 12) {
                if hasLiveFeed {
                    if showWorkLog {
                        CodeLiveWorkFeedView(
                            items: layout.feedItems,
                            streamingBlockId: layout.isStreamingText ? run.entries.last(where: { $0.kind == "text" })?.id : nil,
                            userInput: userInput
                        )
                            .transition(.opacity)
                    } else {
                        // Even when the user manually folds live work, keep steered user messages visible.
                        ForEach(layout.feedItems) { item in
                            if case .userInput(let block) = item {
                                userInput(block)
                                    .morphSubmitRise(distance: 14, initialScale: 1.0)
                            }
                        }
                        if !showsStatusFooter {
                            collapsedLiveWorkHeader(feedItems: layout.feedItems)
                        }
                    }
                }
                ForEach(compactions) { block in
                    CodeCompactionDividerView(meta: block.compaction)
                }

                ForEach(layout.htmlPreviews) { previewBlock in
                    CodeHTMLPreviewBlockView(block: previewBlock)
                }

                ForEach(layout.secretRequests) { secretBlock in
                    CodeSecretRequestCard(
                        block: secretBlock,
                        macSyncLabel: macSyncLabelForSecret?(secretBlock),
                        onSyncFromMac: onSyncSecretFromMac.map { handler in { await handler(secretBlock) } },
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
                    liveStatusSection(hasWorkLog: hasLiveFeed)
                }
            }

            HStack(spacing: 10) {
                if layout.isStreamingText && !showsStatusFooter {
                    MorphRunningDots(dotSize: 2.4, spacing: 2.2)
                }
            }
            .frame(height: AnymorphButtonSize.inline.height)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Single-line live status anchored at the active edge: "Working..", active step detail, or reasoning heading.
    private var liveStatusText: String {
        CodeTurnSummary.liveStatus(
            entries: run.entries,
            approval: run.approval,
            question: run.question,
            isCancelling: run.isCancelling
        )
    }

    private var liveProvider: String? {
        CodeTurnSummary.liveProvider(
            entries: run.entries,
            approval: run.approval,
            question: run.question,
            isCancelling: run.isCancelling
        )
    }

    private var liveStatusLabel: some View {
        HStack(spacing: 6) {
            if let provider = liveProvider {
                CodeProviderMarks(providers: [provider])
            }
            MorphShimmerText(liveStatusText, scale: .footnote, weight: .base)
        }
    }

    private func collapsedLiveWorkHeader(feedItems: [CodeWorkItem]) -> some View {
        let allSteps = feedItems.flatMap { item -> [CodeTurnBlock] in
            if case .steps(let s) = item { return s }
            return []
        }
        let summary = allSteps.isEmpty ? L("Work log") : CodeTurnSummary.groupedSummary(allSteps)
        return Button {
            withAnimation(AnymorphMotion.base) { showWorkLog = true }
        } label: {
            HStack(spacing: 6) {
                Text(summary)
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                    .lineLimit(1)
                CodeProviderMarks(providers: CodeTurnSummary.providers(allSteps))
                CodeDisclosureChevron(expanded: false)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                    .fill(hoveredStatus ? AnymorphColor.bgSubtle : .clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous))
        }
        .buttonStyle(.morphPlain)
        .padding(.horizontal, -6)
        .onHover { hoveredStatus = $0 }
    }

    @ViewBuilder
    private func liveStatusSection(hasWorkLog: Bool) -> some View {
        HStack(spacing: 10) {
            if !hasWorkLog {
                liveStatusLabel
            } else {
                Button {
                    withAnimation(AnymorphMotion.base) { showWorkLog.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        liveStatusLabel
                        if !showWorkLog || hoveredStatus {
                            Image(systemName: showWorkLog ? "chevron.up" : "chevron.right")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(AnymorphColor.fgQuaternary)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                            .fill(hoveredStatus ? AnymorphColor.bgSubtle : .clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous))
                }
                .buttonStyle(.morphPlain)
                .padding(.horizontal, -6)
                .onHover { hoveredStatus = $0 }
            }
            Spacer(minLength: 8)
        }
    }
}

/// A hairline work-log container that hugs short content and caps long tool bursts at `maxHeight` with an
/// internal vertical scrollbar so toggling open a busy group never pushes the conversation off screen.
private struct CodeScrollableRail<Content: View>: View {
    #if os(macOS)
    static var defaultMaxHeight: CGFloat { 280 }
    #else
    static var defaultMaxHeight: CGFloat { 240 }
    #endif

    var maxHeight: CGFloat = defaultMaxHeight
    var verticalPadding: CGFloat = 2
    var railInset: CGFloat = 7
    var anchorBottom: Bool = false
    @ViewBuilder let content: Content
    @State private var contentHeight: CGFloat = 0

    private var isOverflowing: Bool {
        contentHeight > maxHeight
    }

    private var resolvedHeight: CGFloat? {
        guard contentHeight > 0 else { return nil }
        return min(contentHeight, maxHeight)
    }

    var body: some View {
        ScrollView(.vertical) {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, verticalPadding)
                .padding(.trailing, 8)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    ceil(proxy.size.height)
                } action: { newHeight in
                    if abs(newHeight - contentHeight) > 0.5 {
                        contentHeight = newHeight
                    }
                }
        }
        .defaultScrollAnchor(anchorBottom ? .bottom : .top, for: .initialOffset)
        .scrollIndicators(isOverflowing ? .visible : .hidden, axes: .vertical)
        .scrollBounceBehavior(.basedOnSize)
        .scrollDisabled(!isOverflowing)
        .frame(height: resolvedHeight)
        .frame(maxHeight: maxHeight)
        .padding(.leading, 14)
        .overlay(alignment: .leading) {
            Rectangle().fill(AnymorphColor.strokeBase).frame(width: 1)
        }
        .padding(.leading, railInset)
    }
}

/// One quiet T3-style summary line for a run of consecutive tool steps (no left status icon), opening into
/// individual cleaned steps only when tapped. Services the steps reached trail as logos.
struct CodeStepGroupRow: View {
    let steps: [CodeTurnBlock]
    @State private var expanded = false
    @State private var hovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button {
                withAnimation(AnymorphMotion.base) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text(CodeTurnSummary.groupedSummary(steps))
                        .anymorphText(
                            .footnote,
                            weight: .base,
                            color: hovered ? AnymorphColor.fgSecondary : AnymorphColor.fgTertiary,
                            tabular: true
                        )
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    CodeProviderMarks(providers: CodeTurnSummary.providers(steps))
                    if steps.contains(where: \.isRunning) {
                        MorphRunningDots(dotSize: 1.8, spacing: 1.6)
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
            .onHover { hovered = $0 }

            if expanded {
                CodeScrollableRail(
                    verticalPadding: 4,
                    railInset: 6,
                    anchorBottom: steps.contains(where: \.isRunning)
                ) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(steps) { step in
                            CodeStepRow(step: step)
                        }
                    }
                }
                .transition(.opacity)
            }
        }
    }
}

/// One step in an opened group, showing its concise summary without raw shell noise. A step that reached a
/// service leads with its logo and name, as in "Linear  Search issues", in place of "Tool" or "Web". Tapping a
/// step with command/output opens the full command and output tail.
private struct CodeStepRow: View {
    let step: CodeTurnBlock
    @State private var expanded = false
    @State private var pathHovered = false
    @Environment(\.morphOpenFileLocation) private var openFileLocation

    /// The full raw command (when summarized) plus the end of the step's output.
    private var output: String {
        var sections: [String] = []
        if CodeStepKind(block: step) == .execute,
           let rawCmd = step.command?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawCmd.isEmpty,
           rawCmd != step.conciseStepDetail {
            sections.append("$ \(rawCmd)")
        }
        let text = [step.stdout, step.stderr, step.content]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        if !text.isEmpty {
            sections.append(String(text.suffix(2000)))
        }
        return sections.joined(separator: "\n\n")
    }

    var body: some View {
        let kind = CodeStepKind(block: step)
        let rowDetail = step.stepRowDetail
        let detail = rowDetail.isEmpty && step.serviceName == nil ? kind.fallbackDetail : rowDetail
        let output = self.output
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let brand = step.provider.flatMap(MorphBrand.init(provider:)) {
                    MorphBrandMark(brand, size: 12, color: AnymorphColor.fgTertiary)
                        .alignmentGuide(.firstTextBaseline) { $0.height * 0.88 }
                        .padding(.trailing, -4)
                        .help(brand.displayName)
                }
                Text(step.stepVerb)
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                    .fixedSize()
                if let path = step.filePath, !path.isEmpty, let openFileLocation {
                    Button {
                        openFileLocation(path: path)
                    } label: {
                        Text(detail)
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                            .underline(pathHovered)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.morphPlain)
                    .onHover { pathHovered = $0 }
                    .help(L("Open %@", path))
                } else {
                    Text(detail)
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if step.isRunning {
                    MorphRunningDots(dotSize: 1.8, spacing: 1.6)
                } else if step.isFailed {
                    Text(L("Failed"))
                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgTertiary)
                        .fixedSize()
                }
                if !output.isEmpty {
                    CodeDisclosureChevron(expanded: expanded)
                }
            }
            .contentShape(Rectangle())
            .morphPointerCursor(!output.isEmpty)
            .onTapGesture {
                guard !output.isEmpty else { return }
                withAnimation(AnymorphMotion.fast) { expanded.toggle() }
            }
            .accessibilityAddTraits(output.isEmpty ? [] : .isButton)

            if expanded {
                Text(output)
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

/// Which steps of a turn a subagent ran: the steps whose parent is an agent step of the same turn.
struct CodeSubagentTree {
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

/// A subagent's work as one card in the work log: its role and task, whether it still runs, how many steps it took
/// and its summary, opening to the steps themselves.
struct CodeSubagentCard: View {
    let parent: CodeTurnBlock
    let tree: CodeSubagentTree
    @State private var expanded = false
    @State private var hovered = false

    var body: some View {
        let children = tree.children(of: parent)
        let isRunning = parent.isRunning || parent.subagentStatus == "running" || children.contains(where: \.isRunning)
        let isFailed = parent.isFailed || parent.subagentStatus == "failed" || parent.subagentStatus == "error"
        let summary = parent.subagentSummary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(AnymorphMotion.base) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Group {
                        if isRunning {
                            MorphRunningDots(dotSize: 2.2, spacing: 2.0)
                        } else {
                            Image(systemName: isFailed ? "exclamationmark.circle" : "person.2")
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(AnymorphColor.fgTertiary)
                        }
                    }
                    .frame(width: 14)
                    Text(roleLabel)
                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                        .fixedSize()
                    Text(taskLabel)
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 6)
                    Text(statusLabel(isRunning: isRunning, isFailed: isFailed, steps: children.count))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                        .fixedSize()
                    CodeDisclosureChevron(expanded: expanded)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
            .onHover { hovered = $0 }

            if !summary.isEmpty {
                Text(summary)
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                    .lineLimit(expanded ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.leading, 22)
            }

            if expanded, !children.isEmpty {
                CodeScrollableRail(
                    verticalPadding: 2,
                    railInset: 7,
                    anchorBottom: isRunning
                ) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(tree.segments(children)) { segment in
                            switch segment {
                            case .subagent(let nested):
                                CodeSubagentCard(parent: nested, tree: tree)
                            case .run(let run):
                                ForEach(run) { step in
                                    CodeStepRow(step: step)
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
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                .fill(hovered ? AnymorphColor.bgHover : AnymorphColor.bgSubtle)
        )
        .animation(AnymorphMotion.fast, value: hovered)
    }

    private var roleLabel: String {
        let role = parent.subagentRole?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return role.isEmpty ? L("Subagent") : role
    }

    private var taskLabel: String {
        let title = parent.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? parent.stepDetail : title
    }

    private func statusLabel(isRunning: Bool, isFailed: Bool, steps: Int) -> String {
        let state = isRunning ? L("Running") : (isFailed ? L("Failed") : L("Done"))
        let stepCount = steps == 1 ? L("1 step") : L("%@ steps", steps)
        return steps > 0 ? "\(state) · \(stepCount)" : state
    }
}

/// The logos of the services a turn reached, shown inline beside the activity summary.
/// it used. The agent's own tools have no logo and show nothing.
private struct CodeProviderMarks: View {
    let providers: [String]

    var body: some View {
        let brands = providers.compactMap(MorphBrand.init(provider:))
        if !brands.isEmpty {
            HStack(spacing: 4) {
                ForEach(brands, id: \.self) { brand in
                    MorphBrandMark(brand, size: 12, color: AnymorphColor.fgTertiary)
                        .help(brand.displayName)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(brands.map(\.displayName).joined(separator: ", "))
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
public struct CodeHTMLPreviewBlockView: View {
    public let block: CodeTurnBlock

    public init(block: CodeTurnBlock) {
        self.block = block
    }

    public var body: some View {
        let htmlPayload = (block.html ?? block.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !htmlPayload.isEmpty {
            MorphInlineHTMLCardView(
                html: htmlPayload,
                title: block.previewTitle ?? block.title,
                requestedHeight: block.previewHeight.map { CGFloat($0) }
            )
        }
    }
}

/// Dedicated monochrome private secret request card for `CodeTurnBlock` with `kind == "secret_request"`.
/// Keeps values masked (`••••••••`) with an optional show/hide eye toggle and never echoes plaintext into history.
public struct CodeSecretRequestCard: View {
    public let block: CodeTurnBlock
    public var macSyncLabel: String?
    public var onSyncFromMac: (() async -> String?)?
    public var onSubmit: ((_ secretValue: String) async -> Bool)?
    public var onDecline: (() async -> Void)?

    @State private var secretDraft = ""
    @State private var isRevealed = false
    @State private var isSubmitting = false
    @State private var isSyncingFromMac = false
    @State private var syncErrorText: String?
    @State private var localState: LocalState = .none

    private enum LocalState {
        case none
        case submitted
        case syncedFromMac
        case declined
    }

    public init(
        block: CodeTurnBlock,
        macSyncLabel: String? = nil,
        onSyncFromMac: (() async -> String?)? = nil,
        onSubmit: ((_ secretValue: String) async -> Bool)? = nil,
        onDecline: (() async -> Void)? = nil
    ) {
        self.block = block
        self.macSyncLabel = macSyncLabel
        self.onSyncFromMac = onSyncFromMac
        self.onSubmit = onSubmit
        self.onDecline = onDecline
    }

    private var primaryQuestion: CodeQuestionItem? {
        block.questions?.first
    }

    private var isCLIAuthSyncOnly: Bool {
        let preset = (primaryQuestion?.cliPreset ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let envKey = (primaryQuestion?.envKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !preset.isEmpty && envKey.isEmpty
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

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: isCLIAuthSyncOnly ? "terminal" : "lock")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgPrimary)
                Text(labelText)
                    .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                AnymorphBadge(isResolved ? (isDeclined ? L("Skipped") : (localState == .syncedFromMac ? L("Synced from Mac") : L("Submitted"))) : (isCLIAuthSyncOnly ? L("Auth Sync") : L("Encrypted Input")))
            }

            if !reasonText.isEmpty {
                Text(reasonText)
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isResolved {
                HStack(spacing: 6) {
                    Image(systemName: isDeclined ? "minus.circle" : "checkmark.shield")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                    Text(
                        isDeclined
                            ? L("Input skipped.")
                            : (localState == .syncedFromMac
                                ? L("Securely synced from your Mac to the cloud environment.")
                                : L("Secret value securely submitted · ••••••••"))
                    )
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                }
            } else {
                if let onSyncFromMac, let syncLabel = macSyncLabel, !syncLabel.isEmpty {
                    HStack(spacing: 8) {
                        Button {
                            guard !isSyncingFromMac, !isSubmitting else { return }
                            isSyncingFromMac = true
                            syncErrorText = nil
                            Task {
                                let err = await onSyncFromMac()
                                if let err, !err.isEmpty {
                                    syncErrorText = err
                                } else {
                                    secretDraft = ""
                                    isRevealed = false
                                    localState = .syncedFromMac
                                }
                                isSyncingFromMac = false
                            }
                        } label: {
                            HStack(spacing: 6) {
                                if isSyncingFromMac {
                                    ProgressView()
                                        .controlSize(.mini)
                                } else {
                                    Image(systemName: "laptopcomputer.and.arrow.down")
                                        .font(.system(size: 11, weight: .medium))
                                }
                                Text(isSyncingFromMac ? L("Syncing from Mac…") : syncLabel)
                            }
                        }
                        .morphPill(isCLIAuthSyncOnly ? .primary : .plain)
                        .disabled(isSyncingFromMac || isSubmitting)

                        if isCLIAuthSyncOnly, let onDecline {
                            Spacer()
                            Button(L("Skip")) {
                                guard !isSubmitting, !isSyncingFromMac else { return }
                                isSubmitting = true
                                Task {
                                    await onDecline()
                                    localState = .declined
                                    isSubmitting = false
                                }
                            }
                            .morphPill(.plain)
                            .disabled(isSubmitting || isSyncingFromMac)
                        }
                    }
                } else if isCLIAuthSyncOnly {
                    HStack(spacing: 8) {
                        Text(L("Sync cloud authentication in one click from the Mac app."))
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        if let onDecline {
                            Button(L("Skip")) {
                                guard !isSubmitting else { return }
                                isSubmitting = true
                                Task {
                                    await onDecline()
                                    localState = .declined
                                    isSubmitting = false
                                }
                            }
                            .morphPill(.plain)
                            .disabled(isSubmitting)
                        }
                    }
                }

                if let syncErrorText, !syncErrorText.isEmpty {
                    Text(syncErrorText)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !isCLIAuthSyncOnly {
                    HStack(spacing: 6) {
                        Group {
                            if isRevealed {
                                TextField(L("Enter secret value"), text: $secretDraft)
                            } else {
                                SecureField("••••••••", text: $secretDraft)
                            }
                        }
                        .textFieldStyle(.plain)
                        .font(AnymorphFonts.font(.callout, weight: .base, monospaced: true))
                        .foregroundStyle(AnymorphColor.fgPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                                .fill(AnymorphColor.bgSubtle)
                                .overlay(
                                    RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                                        .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
                                )
                        )

                        Button {
                            isRevealed.toggle()
                        } label: {
                            Image(systemName: isRevealed ? "eye.slash" : "eye")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(AnymorphColor.fgSecondary)
                        }
                        .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                        .help(isRevealed ? L("Hide Value") : L("Show Value"))
                        .accessibilityLabel(isRevealed ? L("Hide Value") : L("Show Value"))
                    }

                    if onSubmit != nil || onDecline != nil {
                        HStack(spacing: 8) {
                            if let onDecline {
                                Button(L("Skip")) {
                                    guard !isSubmitting, !isSyncingFromMac else { return }
                                    isSubmitting = true
                                    Task {
                                        await onDecline()
                                        secretDraft = ""
                                        localState = .declined
                                        isSubmitting = false
                                    }
                                }
                                .morphPill(.plain)
                                .disabled(isSubmitting || isSyncingFromMac)
                            }
                            Spacer()
                            if let onSubmit {
                                Button(L("Submit Securely")) {
                                    let trimmed = secretDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                    guard !trimmed.isEmpty, !isSubmitting, !isSyncingFromMac else { return }
                                    isSubmitting = true
                                    Task {
                                        let ok = await onSubmit(trimmed)
                                        if ok {
                                            secretDraft = ""
                                            isRevealed = false
                                            localState = .submitted
                                        }
                                        isSubmitting = false
                                    }
                                }
                                .morphPill(.primary)
                                .disabled(isSubmitting || isSyncingFromMac || secretDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                    } else {
                        Text(L("Entered values are never saved as plain text in the conversation history."))
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    }
                }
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
    }
}

/// Interactive Ask/Answer card for agent-raised questions (tool elicitation & requestUserInput).
/// Strictly follows the monochrome Anymorph design system (`AnymorphCard`, `MorphPillButtonStyle`).
struct CodeQuestionCard: View {
    let question: CodeUserQuestion
    let onSubmit: (_ action: String, _ answers: [String: [String]]) -> Void
    let onSubmitAsync: ((_ action: String, _ answers: [String: [String]]) async -> Bool)?

    @State private var selections: [String: Set<String>] = [:]
    @State private var otherText: [String: String] = [:]
    @State private var isSubmitting = false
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
        onSubmitAsync: @escaping (_ action: String, _ answers: [String: [String]]) async -> Bool
    ) {
        self.question = question
        self.onSubmit = { _, _ in }
        self.onSubmitAsync = onSubmitAsync
    }

    private var canSubmit: Bool {
        guard !isSubmitting else { return false }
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
                Text(msg)
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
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
                        Text(item.question)
                            .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let options = item.options, !options.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(options.enumerated()), id: \.element.id) { optIdx, opt in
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
                    Text(opt.label)
                        .anymorphText(.callout, weight: isSelected ? .strong : .base, color: AnymorphColor.fgPrimary)
                        .multilineTextAlignment(.leading)
                    if let desc = opt.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                        Text(desc)
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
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

        #if os(macOS)
        if questionIndex == 0 && optionIndex < 9 && !isOtherFieldFocused {
            btn.keyboardShortcut(KeyEquivalent(Character("\(optionIndex + 1)")), modifiers: [])
        } else {
            btn
        }
        #else
        btn
        #endif
    }

    @ViewBuilder
    private var declineButton: some View {
        let btn = Button(L("Skip")) {
            submitAction("decline", answers: [:])
        }
        .morphPill(.plain)
        .disabled(isSubmitting)
        #if os(macOS)
        btn.keyboardShortcut(.escape, modifiers: [])
        #else
        btn
        #endif
    }

    @ViewBuilder
    private var submitButton: some View {
        let btn = Button {
            guard canSubmit else { return }
            submitAction("accept", answers: buildAnswers())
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
        #if os(macOS)
        btn.keyboardShortcut(.return, modifiers: .command)
        #else
        btn
        #endif
    }

    private func submitAction(_ action: String, answers: [String: [String]]) {
        guard !isSubmitting else { return }
        isSubmitting = true
        if let onSubmitAsync {
            Task { @MainActor in
                let ok = await onSubmitAsync(action, answers)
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
    @State private var revisionDraft = ""
    @State private var isSubmitting = false
    @FocusState private var isRevisionFocused: Bool

    private var plan: String {
        let content = approval.planContent?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !content.isEmpty { return content }
        let summary = approval.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return summary.isEmpty ? approval.payload : summary
    }

    private var isPending: Bool { approval.status == "pending" }

    private var trimmedRevision: String {
        revisionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            planPreview
            if isPending {
                actions
                if isRevising {
                    revisionField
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
        ScrollView(.vertical, showsIndicators: true) {
            MorphMarkdownText(plan, scale: .callout, preserveLineBreaks: false, imageLoader: imageLoader)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: 360, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                .fill(AnymorphColor.bgSubtle)
        )
        .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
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
        .help(L("Approve the plan and implement with default permissions"))
    }

    private var fullAccessButton: some View {
        Button {
            decide(.implement(accessMode: .fullAccess, clearContext: false))
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "bolt")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(AnymorphColor.accessFull)
                Text(L("Full access"))
            }
        }
        .anymorphButton(size: .md, appearance: .secondary)
        .help(L("Approve the plan and implement with full workspace access"))
    }

    private var freshContextButton: some View {
        Button(L("Fresh context")) {
            decide(.implement(accessMode: .defaultPermissions, clearContext: true))
        }
        .anymorphButton(size: .md, appearance: .secondary)
        .help(L("Compact conversation and implement this plan in a fresh context"))
    }

    private var reviseToggle: some View {
        Button(isRevising ? L("Cancel") : L("Request changes")) {
            isRevising.toggle()
        }
        .anymorphButton(size: .md, appearance: .ghost)
    }

    private var revisionField: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField(L("Describe what to change in the plan"), text: $revisionDraft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(AnymorphFonts.font(.callout, weight: .base))
                .foregroundStyle(AnymorphColor.fgPrimary)
                .lineLimit(1...6)
                .focused($isRevisionFocused)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                        .fill(AnymorphColor.bgSubtle)
                )
                .onSubmit(sendRevision)
                .onAppear { isRevisionFocused = true }
            Button(L("Send revision"), action: sendRevision)
                .anymorphButton(size: .md, appearance: .solid)
                .disabled(trimmedRevision.isEmpty || isSubmitting)
        }
    }

    private func sendRevision() {
        let reason = trimmedRevision
        guard !reason.isEmpty else { return }
        decide(.revise(reason))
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
            if approval.clearContext == true { return L("Implemented in fresh context") }
            return approval.targetAccessMode == .fullAccess ? L("Implemented (Full access)") : L("Plan approved")
        default:
            return CodeApprovalStatus.label(approval.status)
        }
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
struct CodeRequestBubble: View {
    let text: String

    var body: some View {
        Text(text)
            .anymorphText(.reading, weight: .base, color: AnymorphColor.fgPrimary)
            .lineSpacing(2)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 15)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.round, style: .continuous)
                    .fill(AnymorphColor.bgGrouped)
            )
    }
}

/// A note the model wrote on its way to the answer: the same Markdown, size and block rhythm as the final answer,
/// in a dimmer ink. The last note of a turn becomes its answer, so finishing only brightens the ink and nothing
/// reflows. While a note streams, its unfinished last line drops raw markers (`**`, a lone `#`, a table header
/// waiting for its separator) so it never shows syntax that turns into formatting a moment later.
private struct CodeNoteText: View, Equatable {
    let text: String
    var isStreaming = false

    /// Brings the answer's reading ink (0.82 to 0.88 alpha) down to about the secondary ink (0.72).
    private static let noteOpacity = 0.84

    var body: some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        Group {
            if isStreaming {
                let parts = MorphStreamingMarkdown.splitStablePrefix(trimmed)
                if parts.stable.isEmpty {
                    MorphMarkdownText(
                        MorphStreamingMarkdown.stabilize(parts.liveTail),
                        scale: .reading,
                        preserveLineBreaks: false,
                        cacheParse: false
                    )
                } else {
                    VStack(alignment: .leading, spacing: 13) {
                        MorphMarkdownText(
                            parts.stable,
                            scale: .reading,
                            preserveLineBreaks: false,
                            cacheParse: true
                        )
                        .equatable()
                        let stabilizedTail = MorphStreamingMarkdown.stabilize(parts.liveTail)
                        if !stabilizedTail.isEmpty {
                            MorphMarkdownText(
                                stabilizedTail,
                                scale: .reading,
                                preserveLineBreaks: false,
                                cacheParse: false
                            )
                        }
                    }
                }
            } else {
                // A finished note selects across its paragraphs and list items like the answer; a streaming one
                // keeps the SwiftUI blocks that redraw only its live tail.
                MorphMarkdownText(
                    trimmed,
                    scale: .reading,
                    preserveLineBreaks: false,
                    cacheParse: true,
                    selectableText: true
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

