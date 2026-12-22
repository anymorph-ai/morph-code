import MorphCore
import SwiftUI

/// `설정 > 기억` section following Anymorph Design System (`docs/DESIGN_SYSTEM.md`):
/// strictly monochrome semantic colors, `MorphSettingsGroup`/`MorphSettingsRow`, `AnymorphUnderlineTabs`,
/// no nested double cards, no system blue accent, tabular digits on every counter.
struct MorphMemorySettingsSection: View {
    @Bindable var state: MorphAppState

    private enum BrowserTab: String, CaseIterable, Identifiable {
        case summaries
        case items
        case rollouts
        case runs

        var id: String { rawValue }
        var title: String {
            switch self {
            case .summaries: return L("Summary")
            case .items: return L("Memory Items")
            case .rollouts: return L("Thread Summaries")
            case .runs: return L("Run History__v2")
            }
        }
    }

    private enum ScopeFilter: String, CaseIterable, Identifiable {
        case all
        case global
        case project

        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return L("All")
            case .global: return L("Global")
            case .project: return L("Project")
            }
        }
    }

    @State private var selectedTab: BrowserTab = .summaries
    @State private var selectedScopeFilter: ScopeFilter = .all
    @State private var selectedRepoKey: String = ""
    @State private var searchText: String = ""
    @State private var showArchived: Bool = false

    // Summary editor state
    @State private var summaryDocKind: String = "summary" // "summary" | "handbook"
    @State private var summaryScope: CodeMemoryScope = .global
    @State private var summaryDraft: String = ""
    @State private var summaryDirty: Bool = false

    // Add manual item state
    @State private var isAddingItem: Bool = false
    @State private var newItemScope: CodeMemoryScope = .global
    @State private var newItemKind: CodeMemoryKind = .preference
    @State private var newItemTitle: String = ""
    @State private var newItemContent: String = ""
    @State private var newItemPinned: Bool = true

    // Edit item state
    @State private var editingItem: CodeMemoryItem? = nil
    @State private var editTitle: String = ""
    @State private var editContent: String = ""

    // Rollout preview state
    @State private var selectedRollout: CodeMemoryRollout? = nil
    @State private var rolloutDetailLines: [String] = []

    // Confirmation dialogs
    @State private var showForceConsolidateConfirm: Bool = false
    @State private var showResetConfirm: Bool = false
    @State private var pendingRollbackSnapshot: CodeMemorySnapshot? = nil

    private var config: CodeMemoryConfig {
        state.codeMemoryConfig ?? CodeMemoryConfig()
    }

    private var status: CodeMemoryStatus {
        state.codeMemoryStatus ?? CodeMemoryStatus()
    }

    private var repoKeys: [String] {
        status.repoKeys
    }

    var body: some View {
        macContent
            .task {
                await state.refreshCodeMemoryAll(repoKey: selectedRepoKey.isEmpty ? nil : selectedRepoKey)
                syncSummaryDraft()
            }
            .onChange(of: state.codeMemorySummaries) { _, _ in
                if !summaryDirty {
                    syncSummaryDraft()
                }
            }
            .alert(L("Delete All Personal Memory"), isPresented: $showResetConfirm) {
                Button(L("Cancel"), role: .cancel) {}
                Button(L("Remove"), role: .destructive) {
                    Task { await state.resetCodeMemoryAll() }
                }
            } message: {
                Text(L("All saved automatic and manual personal memories, thread summaries, and snapshots will be deleted from local disk. Your settings will be kept."))
            }
            .alert(L("Consolidate Despite Quota Protection"), isPresented: $showForceConsolidateConfirm) {
                Button(L("Cancel"), role: .cancel) {}
                Button(L("Force Consolidate")) {
                    Task { await state.triggerCodeMemoryConsolidate(force: true) }
                }
            } message: {
                Text(L("Your remaining agy quota is below the protection threshold (%@%%). Run consolidation anyway?", config.minAgyQuotaPct))
            }
            .alert(
                L("Roll Back Snapshot"),
                isPresented: Binding(
                    get: { pendingRollbackSnapshot != nil },
                    set: { if !$0 { pendingRollbackSnapshot = nil } }
                )
            ) {
                Button(L("Cancel"), role: .cancel) { pendingRollbackSnapshot = nil }
                Button(L("Restore")) {
                    if let snap = pendingRollbackSnapshot {
                        pendingRollbackSnapshot = nil
                        Task { await state.rollbackCodeMemorySnapshot(snapshotId: snap.id) }
                    }
                }
            } message: {
                Text(L("Restore memory items and summary files to the selected snapshot (%@).", pendingRollbackSnapshot?.id ?? ""))
            }
    }

    // MARK: - macOS Content

    private var macContent: some View {
        VStack(alignment: .leading, spacing: 24) {
            generalAndStatusGroup
            modelAndGuardGroup
            browserGroup
            dangerGroup
        }
    }

    private var generalAndStatusGroup: some View {
        MorphSettingsGroup(
            L("Personal Memory"),
            footnote: L("Masks secrets in idle threads locally, then runs a 2-phase pipeline (gpt-6-luna extraction → gemini-4-neon consolidation) shared across all harnesses (agy, claude, codex, morphcode).")
        ) {
            MorphSettingsRow(
                L("Enable Automatic Personal Memory"),
                detail: L("Off by default. When enabled, automatically extracts preferences, corrections, and decisions from idle threads")
            ) {
                Toggle("", isOn: configBinding(\.enabled))
                    .labelsHidden()
                    .toggleStyle(AnymorphSwitchStyle())
            }
            AnymorphDivider()
            MorphSettingsRow(
                L("Include Tool & Web Search Threads"),
                detail: L("When off, excludes threads that called web search or external MCP tools from automatic extraction")
            ) {
                Toggle("", isOn: configBinding(\.allowToolAssistedMemories))
                    .labelsHidden()
                    .toggleStyle(AnymorphSwitchStyle())
            }
            AnymorphDivider()
            MorphSettingsRow(
                L("Include Imported CLI Sessions"),
                detail: L("Also extract from past Claude and Codex CLI sessions imported with ⌘⇧I")
            ) {
                Toggle("", isOn: configBinding(\.includeImportedSessions))
                    .labelsHidden()
                    .toggleStyle(AnymorphSwitchStyle())
            }
            AnymorphDivider()
            statusBarRow
        }
    }

    private var statusBarRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(statusHeadline)
                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary, tabular: true)
                    if status.suggestedPruneCount > 0 {
                        AnymorphBadge(L("Prune Suggestions %@", status.suggestedPruneCount))
                    }
                    if status.agyQuotaGuardBlocked {
                        AnymorphBadge(L("Deferred by Quota"))
                    }
                }
                Text(statusSubline)
                    .anymorphText(.caption, weight: .base, color: status.lastError?.isEmpty == false ? AnymorphColor.caution : AnymorphColor.fgTertiary, tabular: true)
                    .lineLimit(2)
            }
            HStack(spacing: 8) {
                Button(L("Refresh")) {
                    Task { await state.refreshCodeMemoryAll(repoKey: selectedRepoKey.isEmpty ? nil : selectedRepoKey) }
                }
                .anymorphButton(size: .md, appearance: .ghost)
                .disabled(state.isLoadingCodeMemory)

                Button(state.isConsolidatingCodeMemory ? L("Consolidating…") : L("Consolidate Now")) {
                    if status.agyQuotaGuardBlocked {
                        showForceConsolidateConfirm = true
                    } else {
                        Task { await state.triggerCodeMemoryConsolidate(force: false) }
                    }
                }
                .anymorphButton(size: .md, appearance: .secondary)
                .disabled(state.isConsolidatingCodeMemory || status.consolidating)

                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var statusHeadline: String {
        L("%1$@ memories (%2$@ pinned) · %3$@ pending extraction · %4$@ unconsolidated", status.activeItems, status.pinnedItems, status.pendingExtractCount, status.unconsolidatedCount)
    }

    private var statusSubline: String {
        var parts: [String] = []
        if let last = status.lastConsolidateAt, !last.isEmpty {
            parts.append(L("Last consolidated: %@", shortTimestamp(last)))
        } else {
            parts.append(L("Never consolidated"))
        }
        if let q = status.agyQuotaRemainingPct {
            parts.append(String(format: L("%.0f%% agy remaining"), q))
        }
        if let err = status.lastError, !err.isEmpty {
            parts.append(L("Recent notice: %@", err))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Model & Protection Settings

    private var modelAndGuardGroup: some View {
        MorphSettingsGroup(L("Models & Protection")) {
            MorphSettingsRow(L("Phase 1 Extraction Model"), detail: L("Extracts signals from idle threads in parallel (gpt-6-luna)")) {
                MorphPopupButton(
                    config.extractReasoningEffort == "none" ? "gpt-6-luna · none" : "gpt-6-luna · low",
                    menuWidth: 220,
                    name: "memory-extract-effort"
                ) {
                    MorphMenuItem(L("gpt-6-luna · low (Recommended)"), isSelected: config.extractReasoningEffort == "low") {
                        updateConfig { $0.extractModel = "gpt-6-luna"; $0.extractReasoningEffort = "low" }
                    }
                    MorphMenuItem(L("gpt-6-luna · none (Lowest Latency)"), isSelected: config.extractReasoningEffort == "none") {
                        updateConfig { $0.extractModel = "gpt-6-luna"; $0.extractReasoningEffort = "none" }
                    }
                }
            }
            AnymorphDivider()
            MorphSettingsRow(L("Phase 2 Consolidation Model"), detail: L("Deduplicates, resolves conflicts, and summarizes in an isolated tool-free Plan session")) {
                MorphPopupButton(
                    config.consolidateModel == "agy/gemini-4-neon-high" ? "gemini-4-neon · high" : "gemini-4-neon · medium",
                    menuWidth: 230,
                    name: "memory-consolidate-model"
                ) {
                    MorphMenuItem(L("gemini-4-neon · medium (Recommended)"), isSelected: config.consolidateModel == "agy/gemini-4-neon-medium") {
                        updateConfig { $0.consolidateModel = "agy/gemini-4-neon-medium" }
                    }
                    MorphMenuItem(L("gemini-4-neon · high (High Precision)"), isSelected: config.consolidateModel == "agy/gemini-4-neon-high") {
                        updateConfig { $0.consolidateModel = "agy/gemini-4-neon-high" }
                    }
                }
            }
            AnymorphDivider()
            MorphSettingsRow(L("agy Quota Protection Threshold"), detail: L("Defers automatic consolidation when remaining quota across available accounts falls below this value")) {
                AnymorphStepper("\(config.minAgyQuotaPct)%", value: configBinding(\.minAgyQuotaPct), in: 0...80, step: 5)
            }
            AnymorphDivider()
            MorphSettingsRow(L("Idle Threshold"), detail: L("Only extract from threads idle for at least this duration since the last turn")) {
                AnymorphStepper(L("%@ min", config.idleMinutes), value: configBinding(\.idleMinutes), in: 5...120, step: 5)
            }
            AnymorphDivider()
            MorphSettingsRow(L("Disable Codex CLI Built-In Memory"), detail: L("Disables memories in the managed CODEX_HOME when personal memory is enabled to prevent duplicate injection")) {
                Toggle("", isOn: configBinding(\.disableCodexNativeMemory))
                    .labelsHidden()
                    .toggleStyle(AnymorphSwitchStyle())
            }
            AnymorphDivider()
            MorphSettingsRow(L("Disable Claude CLI Auto Memory"), detail: L("Passes CLAUDE_CODE_DISABLE_AUTO_MEMORY=1 to prevent duplicate memory storage")) {
                Toggle("", isOn: configBinding(\.disableClaudeAutoMemory))
                    .labelsHidden()
                    .toggleStyle(AnymorphSwitchStyle())
            }
        }
    }

    // MARK: - Browser (Underline Tabs)

    private var browserGroup: some View {
        VStack(alignment: .leading, spacing: 12) {
            AnymorphUnderlineTabs(
                items: BrowserTab.allCases,
                selection: $selectedTab,
                title: { $0.title },
                count: { tab in
                    switch tab {
                    case .summaries: return nil
                    case .items: return status.activeItems > 0 ? status.activeItems : nil
                    case .rollouts: return status.rolloutCount > 0 ? status.rolloutCount : nil
                    case .runs: return state.codeMemoryRuns.isEmpty ? nil : state.codeMemoryRuns.count
                    }
                }
            )

            switch selectedTab {
            case .summaries:
                summariesTabView
            case .items:
                itemsTabView
            case .rollouts:
                rolloutsTabView
            case .runs:
                runsAndSnapshotsTabView
            }
        }
    }

    private var summariesTabView: some View {
        MorphSettingsGroup(L("Edit Summary & Handbook")) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    AnymorphSegmentControl(
                        items: [CodeMemoryScope.global, CodeMemoryScope.project],
                        selection: $summaryScope,
                        label: { $0.label }
                    )
                    .frame(width: 160)
                    .onChange(of: summaryScope) { _, next in
                        if next == .project && selectedRepoKey.isEmpty, let first = repoKeys.first {
                            selectedRepoKey = first
                            Task { await state.refreshCodeMemorySummaries(repoKey: first) }
                        }
                        syncSummaryDraft()
                    }

                    if summaryScope == .project {
                        MorphPopupButton(
                            selectedRepoKey.isEmpty ? L("Select Repository") : selectedRepoKey,
                            menuWidth: 240,
                            name: "memory-summary-repo"
                        ) {
                            ForEach(repoKeys, id: \.self) { key in
                                MorphMenuItem(key, isSelected: selectedRepoKey == key) {
                                    selectedRepoKey = key
                                    Task {
                                        await state.refreshCodeMemorySummaries(repoKey: key)
                                        syncSummaryDraft()
                                    }
                                }
                            }
                        }
                    }

                    MorphPopupButton(
                        summaryDocKind == "handbook" ? L("MEMORY.md (Handbook)") : L("memory_summary.md (Injected Summary)"),
                        menuWidth: 230,
                        name: "memory-doc-kind"
                    ) {
                        MorphMenuItem(L("memory_summary.md (Injected Summary)"), isSelected: summaryDocKind == "summary") {
                            summaryDocKind = "summary"
                            syncSummaryDraft()
                        }
                        MorphMenuItem(L("MEMORY.md (Handbook)"), isSelected: summaryDocKind == "handbook") {
                            summaryDocKind = "handbook"
                            syncSummaryDraft()
                        }
                    }

                    Spacer()

                    Text("\(currentSummaryTokenCount) tok")
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary, tabular: true)
                }

                TextEditor(text: $summaryDraft)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(AnymorphColor.fgPrimary)
                    .scrollContentBackground(.hidden)
                    .padding(10)
                    .frame(minHeight: 200, maxHeight: 300)
                    .background(
                        RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                            .fill(AnymorphColor.bgBase)
                            .overlay(
                                RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                                    .stroke(AnymorphColor.strokeBase, lineWidth: 1)
                            )
                    )
                    .onChange(of: summaryDraft) { _, _ in
                        summaryDirty = true
                    }

                HStack {
                    Text(summaryDocKind == "summary"
                         ? L("Index automatically injected into the system/first-turn context at thread start.")
                         : L("Detailed handbook generated from canonical items, referenced via MCP memory_read."))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    Spacer()
                    Button(L("Save")) {
                        let repo = summaryScope == .project ? selectedRepoKey : nil
                        Task {
                            await state.saveCodeMemorySummary(
                                scope: summaryScope,
                                repoKey: repo,
                                document: summaryDocKind,
                                content: summaryDraft
                            )
                            summaryDirty = false
                        }
                    }
                    .anymorphButton(size: .md, appearance: .solid)
                    .disabled(!summaryDirty || (summaryScope == .project && selectedRepoKey.isEmpty))
                }
            }
            .padding(14)
        }
    }

    private var currentSummaryTokenCount: Int {
        guard let sums = state.codeMemorySummaries else { return 0 }
        switch (summaryScope, summaryDocKind) {
        case (.global, "handbook"): return sums.globalHandbookTokens
        case (.global, _): return sums.globalSummaryTokens
        case (.project, "handbook"): return sums.projectHandbookTokens
        case (.project, _): return sums.projectSummaryTokens
        }
    }

    private func syncSummaryDraft() {
        guard let sums = state.codeMemorySummaries else {
            summaryDraft = ""
            summaryDirty = false
            return
        }
        switch (summaryScope, summaryDocKind) {
        case (.global, "handbook"): summaryDraft = sums.globalHandbook
        case (.global, _): summaryDraft = sums.globalSummary
        case (.project, "handbook"): summaryDraft = sums.projectHandbook ?? ""
        case (.project, _): summaryDraft = sums.projectSummary ?? ""
        }
        summaryDirty = false
    }

    private var filteredItems: [CodeMemoryItem] {
        state.codeMemoryItems.filter { item in
            if !showArchived && (item.status == .archived || item.status == .superseded || item.status == .forgotten) {
                return false
            }
            switch selectedScopeFilter {
            case .all: break
            case .global: if item.scope != .global { return false }
            case .project: if item.scope != .project { return false }
            }
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !q.isEmpty {
                let hay = "\(item.title) \(item.content) \(item.repoKey ?? "")".lowercased()
                if !hay.contains(q) { return false }
            }
            return true
        }
    }

    private var itemsTabView: some View {
        MorphSettingsGroup(L("Memory Items")) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    AnymorphSegmentControl(
                        items: ScopeFilter.allCases,
                        selection: $selectedScopeFilter,
                        label: { $0.title }
                    )
                    .frame(width: 200)

                    AnymorphTextField(L("Search…"), text: $searchText, leadingSystemImage: "magnifyingglass", appearance: .filled)
                        .frame(maxWidth: 220)

                    Toggle(L("Include Archived & Forgotten"), isOn: $showArchived)
                        .toggleStyle(AnymorphSwitchStyle())
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)

                    Spacer()

                    Button(isAddingItem ? L("Close") : L("Add Manually")) {
                        isAddingItem.toggle()
                    }
                    .anymorphButton(size: .md, appearance: .secondary)
                }

                if isAddingItem {
                    addItemForm
                }

                if filteredItems.isEmpty {
                    Text(L("No memory items to display."))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                        .padding(.vertical, 16)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(filteredItems.enumerated()), id: \.element.id) { idx, item in
                            if idx > 0 { AnymorphDivider() }
                            memoryItemRow(item)
                        }
                    }
                }
            }
            .padding(14)
        }
    }

    private var addItemForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                AnymorphSegmentControl(
                    items: [CodeMemoryScope.global, CodeMemoryScope.project],
                    selection: $newItemScope,
                    label: { $0.label }
                )
                .frame(width: 150)

                MorphPopupButton(
                    newItemKind.label,
                    menuWidth: 140,
                    name: "new-memory-kind"
                ) {
                    ForEach(CodeMemoryKind.allCases, id: \.self) { k in
                        MorphMenuItem(k.label, isSelected: newItemKind == k) {
                            newItemKind = k
                        }
                    }
                }

                Toggle(L("Pin (protect from auto-deletion)"), isOn: $newItemPinned)
                    .toggleStyle(AnymorphSwitchStyle())
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
            }
            AnymorphTextField(L("Short title (optional)"), text: $newItemTitle, appearance: .outlined)
            AnymorphTextField(L("What to remember (1–2 specific, verifiable sentences)"), text: $newItemContent, appearance: .outlined)
            HStack {
                Spacer()
                Button(L("Save")) {
                    let content = newItemContent.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !content.isEmpty else { return }
                    let repo = newItemScope == .project ? (selectedRepoKey.isEmpty ? repoKeys.first : selectedRepoKey) : nil
                    Task {
                        let saved = await state.createCodeMemoryItem(CodeMemoryItemCreateInput(
                            scope: newItemScope,
                            repoKey: repo,
                            kind: newItemKind,
                            title: newItemTitle.isEmpty ? nil : newItemTitle,
                            content: content,
                            pinned: newItemPinned
                        ))
                        if saved != nil {
                            newItemTitle = ""
                            newItemContent = ""
                            isAddingItem = false
                        }
                    }
                }
                .anymorphButton(size: .md, appearance: .solid)
                .disabled(!newItemContent.hasNonWhitespaceContent)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                .fill(AnymorphColor.bgBase)
                .overlay(
                    RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                        .stroke(AnymorphColor.strokeBase, lineWidth: 1)
                )
        )
    }

    private func memoryItemRow(_ item: CodeMemoryItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if editingItem?.id == item.id {
                AnymorphTextField(L("Title"), text: $editTitle, appearance: .outlined)
                AnymorphTextField(L("Content"), text: $editContent, appearance: .outlined)
                HStack {
                    Spacer()
                    Button(L("Cancel")) { editingItem = nil }
                        .anymorphButton(size: .inline, appearance: .ghost)
                    Button(L("Save")) {
                        let id = item.id
                        let t = editTitle
                        let c = editContent
                        editingItem = nil
                        Task {
                            await state.patchCodeMemoryItem(id: id, input: CodeMemoryItemPatchInput(title: t, content: c))
                        }
                    }
                    .anymorphButton(size: .inline, appearance: .solid)
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.title)
                        .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    AnymorphBadge(item.scope == .global ? L("Global") : (item.repoKey ?? L("Project")))
                    AnymorphBadge(item.kind.label)
                    if item.pinned {
                        AnymorphBadge(L("Pin"))
                    }
                    if item.status != .active {
                        AnymorphBadge(item.status.label)
                    }
                    Spacer(minLength: 4)
                    Text(L("Cited %1$@ · Confirmed %2$@", item.usageCount, item.confirmCount))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                }

                Text(item.content)
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let pruneReason = item.suggestedPrune, !pruneReason.isEmpty {
                    HStack(spacing: 8) {
                        AnymorphBadge(L("Prune Suggested"))
                        Text(pruneReason)
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
                        Spacer()
                        Button(L("Dismiss Suggestion")) {
                            Task {
                                await state.patchCodeMemoryItem(id: item.id, input: CodeMemoryItemPatchInput(suggestedPrune: ""))
                            }
                        }
                        .anymorphButton(size: .inline, appearance: .ghost)
                        Button(L("Approve Archive")) {
                            Task {
                                await state.patchCodeMemoryItem(id: item.id, input: CodeMemoryItemPatchInput(pinned: false, status: .archived, suggestedPrune: ""))
                            }
                        }
                        .anymorphButton(size: .inline, appearance: .secondary)
                    }
                    .padding(.top, 2)
                }

                HStack(spacing: 8) {
                    Button(item.pinned ? L("Unpin") : L("Pin")) {
                        Task {
                            await state.patchCodeMemoryItem(id: item.id, input: CodeMemoryItemPatchInput(pinned: !item.pinned))
                        }
                    }
                    .anymorphButton(size: .inline, appearance: .ghost)

                    Button(L("Edit")) {
                        editingItem = item
                        editTitle = item.title
                        editContent = item.content
                    }
                    .anymorphButton(size: .inline, appearance: .ghost)

                    if item.status == .active {
                        Button(L("Forget")) {
                            Task { await state.forgetCodeMemoryItem(id: item.id) }
                        }
                        .anymorphButton(size: .inline, appearance: .ghost)
                    } else {
                        Button(L("Restore__v2")) {
                            Task {
                                await state.patchCodeMemoryItem(id: item.id, input: CodeMemoryItemPatchInput(status: .active))
                            }
                        }
                        .anymorphButton(size: .inline, appearance: .secondary)
                    }
                }
            }
        }
        .padding(.vertical, 10)
    }

    // MARK: - Rollouts Tab

    private var rolloutsTabView: some View {
        MorphSettingsGroup(L("Thread Summaries (Progressive Disclosure)")) {
            VStack(alignment: .leading, spacing: 10) {
                if state.codeMemoryRollouts.isEmpty {
                    Text(L("No thread summaries extracted yet."))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                        .padding(.vertical, 12)
                } else {
                    ForEach(Array(state.codeMemoryRollouts.enumerated()), id: \.element.id) { idx, rollout in
                        if idx > 0 { AnymorphDivider() }
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rollout.slug)
                                    .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                                if let summary = rollout.rolloutSummary, !summary.isEmpty {
                                    Text(summary)
                                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
                                        .lineLimit(2)
                                }
                            }
                            Spacer()
                            Button(L("View Source")) {
                                Task {
                                    if let full = await state.fetchCodeMemoryRolloutDetail(slug: rollout.slug) {
                                        let content = full.content ?? ""
                                        let lines = await Task.detached(priority: .userInitiated) {
                                            content.split(separator: "\n", omittingEmptySubsequences: false)
                                                .prefix(4_000)
                                                .map(String.init)
                                        }.value
                                        selectedRollout = full
                                        rolloutDetailLines = lines
                                    }
                                }
                            }
                            .anymorphButton(size: .inline, appearance: .secondary)
                        }
                        .padding(.vertical, 6)
                    }
                }

                if let open = selectedRollout {
                    AnymorphDivider()
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(open.fileName)
                                .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                            Spacer()
                            Button(L("Close")) { selectedRollout = nil }
                                .anymorphButton(size: .inline, appearance: .ghost)
                        }
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 1) {
                                ForEach(Array(rolloutDetailLines.enumerated()), id: \.offset) { _, line in
                                    Text(line.isEmpty ? " " : line)
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(AnymorphColor.fgSecondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .textSelection(.enabled)
                        }
                        .frame(maxHeight: 200)
                    }
                }
            }
            .padding(14)
        }
    }

    // MARK: - Runs & Snapshots Tab

    private var runsAndSnapshotsTabView: some View {
        VStack(alignment: .leading, spacing: 16) {
            MorphSettingsGroup(L("Pre-Consolidation Snapshots (Last 10 · One-Click Rollback)")) {
                VStack(alignment: .leading, spacing: 0) {
                    if state.codeMemorySnapshots.isEmpty {
                        Text(L("No saved snapshots. Snapshots are created automatically before Phase 2 consolidation."))
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                            .padding(14)
                    } else {
                        ForEach(Array(state.codeMemorySnapshots.enumerated()), id: \.element.id) { idx, snap in
                            if idx > 0 { AnymorphDivider() }
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(snap.id)
                                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary, monospaced: true)
                                    Text(L("%1$@ items · %2$@", snap.itemCount, shortTimestamp(snap.createdAt)))
                                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                                }
                                Spacer()
                                Button(L("Roll Back")) {
                                    pendingRollbackSnapshot = snap
                                }
                                .anymorphButton(size: .inline, appearance: .secondary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                        }
                    }
                }
            }

            MorphSettingsGroup(L("Pipeline Run History")) {
                VStack(alignment: .leading, spacing: 0) {
                    if state.codeMemoryRuns.isEmpty {
                        Text(L("No run history yet."))
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                            .padding(14)
                    } else {
                        ForEach(Array(state.codeMemoryRuns.enumerated()), id: \.element.id) { idx, run in
                            if idx > 0 { AnymorphDivider() }
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    AnymorphBadge(run.phase)
                                    AnymorphBadge(run.status)
                                    Text(run.modelId.isEmpty ? "-" : run.modelId)
                                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                                    if run.budgetRetried {
                                        AnymorphBadge(L("Budget Recompressed"))
                                    }
                                    if run.budgetFallback {
                                        AnymorphBadge(L("Deterministic Fallback"))
                                    }
                                    Spacer()
                                    Text("\(run.tokensIn + run.tokensOut) tok · \(run.durationMs)ms")
                                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                                }
                                if let err = run.error, !err.isEmpty {
                                    Text(err)
                                        .anymorphText(.caption, weight: .base, color: AnymorphColor.caution)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Danger Zone

    private var dangerGroup: some View {
        MorphSettingsGroup(L("Reset")) {
            MorphSettingsRow(
                L("Delete All Personal Memory"),
                detail: L("Deletes memory.db, summary and handbook Markdown files, thread summaries, and snapshots")
            ) {
                Button(L("Delete All…")) {
                    showResetConfirm = true
                }
                .anymorphButton(size: .md, appearance: .light)
            }
        }
    }

    // MARK: - Helpers

    private func configBinding<Value>(_ keyPath: WritableKeyPath<CodeMemoryConfig, Value>) -> Binding<Value> {
        Binding(
            get: { config[keyPath: keyPath] },
            set: { newValue in
                updateConfig { $0[keyPath: keyPath] = newValue }
            }
        )
    }

    private func updateConfig(_ mutate: (inout CodeMemoryConfig) -> Void) {
        var next = config
        mutate(&next)
        state.codeMemoryConfig = next
        Task { await state.saveCodeMemoryConfig(next) }
    }

    private func shortTimestamp(_ iso: String) -> String {
        if iso.count >= 16 {
            return String(iso.prefix(16)).replacingOccurrences(of: "T", with: " ")
        }
        return iso
    }
}
