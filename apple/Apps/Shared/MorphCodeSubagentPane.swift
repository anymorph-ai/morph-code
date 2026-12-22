import SwiftUI
import MorphCore

/// Right inspector tab pane that renders a delegated subagent as an independent read-only thread
/// using `MorphCodeWorkspaceView` (same message, tool-step, terminal, diff, and Markdown renderer
/// as the main thread, with no composer). Falls back to rendering the parent card's nested steps
/// and summary when inspecting legacy turns without a dedicated subagent thread.
struct MorphCodeSubagentPane: View {
    @Bindable var state: MorphAppState
    let parent: CodeThread?
    let tab: CodeInspectorTab
    @Environment(\.morphTabPaneVisibility) private var paneVisibility
    @State private var observedLiveRun: CodeLiveRun?

    private var isTabShowing: Bool {
        state.isCodeInspectorPresented
            && state.codeInspectorTabs.activeId == tab.id
            && (paneVisibility?.isVisible ?? true)
    }

    private var isParentReachable: Bool {
        guard parent != nil else { return false }
        return state.localBridgeOnline
    }

    private var tabSubagentThreadId: String? {
        if let tid = tab.subagentThreadId?.trimmingCharacters(in: .whitespacesAndNewlines), !tid.isEmpty {
            return tid
        }
        return nil
    }

    private var cachedSubagentMeta: CodeSubagentTabMeta? {
        if let tid = tabSubagentThreadId, let meta = state.codeSubagentBox(for: tid).meta {
            return meta
        }
        if let callId = tab.subagentToolCallId, let meta = state.codeSubagentBox(for: callId).meta {
            return meta
        }
        return nil
    }

    /// Consults parent blocks only for legacy tabs that do not yet carry a dedicated `subagentThreadId`,
    /// avoiding 30fps `codeLiveRuns[parentId]?.entries` observation on modern thread-backed subagents.
    private var legacyParentMatch: (block: CodeTurnBlock, children: [CodeTurnBlock])? {
        guard tabSubagentThreadId == nil else { return nil }
        return state.codeSubagentBlockMatch(for: tab, in: parent?.id)
    }

    /// Resolves the subagent thread ID from the tab, cached O(1) metadata, or a legacy live update.
    private var resolvedSubagentThreadId: String? {
        if let tid = tabSubagentThreadId {
            return tid
        }
        if let metaId = cachedSubagentMeta?.subagentThreadId,
           !metaId.isEmpty,
           metaId != tab.subagentToolCallId {
            return metaId
        }
        if let tid = legacyParentMatch?.block.subagentThreadId?.trimmingCharacters(in: .whitespacesAndNewlines), !tid.isEmpty {
            return tid
        }
        return nil
    }

    private var subagentThread: CodeThread? {
        resolvedSubagentThreadId.flatMap { state.codeSubagentBox(for: $0).thread }
    }

    private var parentModelOptions: [CodeModelOption] {
        guard parent != nil else { return state.availableCodeModels }
        return state.cachedLocalCodeModels
    }

    private var roleTitle: String {
        for candidate in [
            subagentThread?.subagentRole,
            tab.subagentRole,
            cachedSubagentMeta?.role,
            legacyParentMatch?.block.subagentRole,
            tab.title,
            subagentThread?.title,
        ] {
            if let s = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s
            }
        }
        return L("Subagent")
    }

    private var rawModelId: String? {
        [
            subagentThread?.model,
            cachedSubagentMeta?.model,
            tab.subagentModel,
            legacyParentMatch?.block.subagentModel,
        ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    private var modelDisplayName: String? {
        guard let rawModelId else { return nil }
        return CodeModelMenu.name(of: rawModelId, in: parentModelOptions)
    }

    private var effortDisplayLabel: String? {
        let explicit = subagentThread?.reasoningEffort
            ?? cachedSubagentMeta?.effort
            ?? tab.subagentEffort
            ?? legacyParentMatch?.block.subagentEffort
        guard let rawModelId else { return explicit?.label }
        return CodeModelMenu.displayEffort(for: rawModelId, explicit: explicit, in: parentModelOptions)?.label
    }

    private var isRunning: Bool {
        if let subId = resolvedSubagentThreadId {
            let subBox = state.codeSubagentBox(for: subId)
            if state.codeThreadBox(for: subId).hasLiveRun || subBox.thread?.status == "running" {
                return true
            }
            if let meta = subBox.meta {
                return meta.isRunning
            }
            return false
        }
        if let meta = cachedSubagentMeta {
            return meta.isRunning
        }
        if let match = legacyParentMatch {
            return match.block.isRunning
                || match.block.subagentStatus == "running"
                || match.children.contains(where: \.isRunning)
        }
        return false
    }

    private var isFailed: Bool {
        if isRunning { return false }
        if subagentThread?.status == "error" { return true }
        if let status = cachedSubagentMeta?.status, status == "failed" || status == "error" {
            return true
        }
        if let block = legacyParentMatch?.block {
            return block.isFailed || block.subagentStatus == "failed" || block.subagentStatus == "error"
        }
        return false
    }

    private var activeLiveRun: CodeLiveRun? {
        guard isTabShowing, let subId = resolvedSubagentThreadId else { return nil }
        return state.codeThreadBox(for: subId).liveRun
    }

    private func syncLiveRunObservation(_ target: CodeLiveRun?) {
        guard observedLiveRun !== target else { return }
        observedLiveRun?.endVisibleObservation()
        observedLiveRun = target
        target?.beginVisibleObservation()
    }

    var body: some View {
        let currentLiveRun = activeLiveRun
        VStack(spacing: 0) {
            headerBar

            if let subId = resolvedSubagentThreadId {
                MorphCodeWorkspaceView(
                    state: state,
                    boundThreadId: subId,
                    isActive: isTabShowing,
                    isReadOnly: true
                )
                .id(subId)
            } else {
                fallbackTimeline
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AnymorphColor.bgBase)
        .onChange(of: currentLiveRun.map(ObjectIdentifier.init), initial: true) { _, _ in
            syncLiveRunObservation(currentLiveRun)
        }
        .onDisappear {
            syncLiveRunObservation(nil)
        }
        .onChange(of: resolvedSubagentThreadId) { _, newThreadId in
            guard let newThreadId, !newThreadId.isEmpty, tab.subagentThreadId != newThreadId else { return }
            let newModel = legacyParentMatch?.block.subagentModel
            let newEffort = legacyParentMatch?.block.subagentEffort
            state.updateCodeInspectorTab(tab.id) { current in
                current.subagentThreadId = newThreadId
                if let newModel, !newModel.isEmpty {
                    current.subagentModel = newModel
                }
                if let newEffort {
                    current.subagentEffort = newEffort
                }
            }
        }
        .task(id: "\(resolvedSubagentThreadId ?? "")|\(parent?.id ?? "")|\(isTabShowing)|\(isParentReachable)|\(cachedSubagentMeta?.isRunning ?? false)") {
            guard isTabShowing, isParentReachable, let subId = resolvedSubagentThreadId else { return }
            let subBox = state.codeSubagentBox(for: subId)
            let threadBox = state.codeThreadBox(for: subId)
            let thread = subBox.thread
            let isTerminal = thread != nil && thread?.status != "running" && !threadBox.hasLiveRun
            let hasAssistantReply = state.unobservedCodeMessages(for: subId).contains { $0.role == "assistant" }
            if isTerminal && hasAssistantReply {
                return
            }
            await state.attachCodeSubagentThread(
                threadId: subId,
                parentThreadId: parent?.id,
                isRunningHint: isRunning
            )
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "person.2")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AnymorphColor.fgTertiary)
                .frame(width: 14)

            VStack(alignment: .leading, spacing: 1) {
                Text(roleTitle)
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(spacing: 6) {
                    if let model = modelDisplayName {
                        Text(model)
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                            .lineLimit(1)
                        Text("·")
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    }
                    if let effort = effortDisplayLabel {
                        Text(effort)
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                            .lineLimit(1)
                        Text("·")
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    }
                    HStack(spacing: 4) {
                        if isRunning {
                            MorphAntigravityDots(dotSize: 2.0, spacing: 1.8)
                        }
                        Text(isRunning ? L("Running") : (isFailed ? L("Failed") : L("Done")))
                            .anymorphText(
                                .caption,
                                weight: .base,
                                color: isFailed ? AnymorphColor.statusError : AnymorphColor.fgTertiary
                            )
                    }
                }
            }

            Spacer(minLength: 8)
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(AnymorphColor.bgBase)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AnymorphColor.strokeLight).frame(height: 1)
        }
    }

    // MARK: - Legacy fallback timeline

    private var fallbackTimeline: some View {
        let match = legacyParentMatch
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if let taskTitle = (match?.block.title ?? tab.title)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !taskTitle.isEmpty {
                    HStack {
                        Spacer(minLength: 24)
                        Text(taskTitle)
                            .anymorphText(.callout, weight: .base, color: AnymorphColor.fgPrimary)
                            .textSelection(.enabled)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous)
                                    .fill(AnymorphColor.bgSubtle)
                            )
                    }
                }

                if let children = match?.children, !children.isEmpty {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(children) { step in
                            CodeStepRow(step: step).equatable()
                        }
                    }
                }

                let responseText: String = {
                    let content = match?.block.content?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !content.isEmpty { return content }
                    return match?.block.subagentSummary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                }()
                if !responseText.isEmpty {
                    MorphMarkdownText(responseText)
                        .equatable()
                } else if isRunning {
                    HStack(spacing: 8) {
                        MorphAntigravityDots(dotSize: 2.4, spacing: 2.2)
                        Text(L("Running subagent"))
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.automatic)
    }
}
