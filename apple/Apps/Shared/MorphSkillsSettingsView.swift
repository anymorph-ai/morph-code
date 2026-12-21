import SwiftUI
import MorphCore
#if canImport(AppKit)
import AppKit
#endif

private struct PendingSkillDiscardAction: Identifiable {
    let id = UUID()
    let apply: @MainActor () -> Void
}

/// Master-detail browser and in-place Markdown editor for local skills
/// (`~/.morph-code/skills/<slug>/SKILL.md`).
struct MorphSkillsSettingsSection: View {
    @Bindable var state: MorphAppState
    let isTwoColumn: Bool
    @Binding var isEditing: Bool

    @State private var selection: CodeSkillSelection?
    @State private var searchText = ""

    @State private var editorDraft = CodeSkillEditorDraft.new()
    @State private var isEditingDraft = false
    @State private var isSaving = false
    @State private var isDeleting = false

    @State private var pendingDeleteSkill: CodeSkillItem? = nil
    @State private var pendingDiscardAction: PendingSkillDiscardAction? = nil

    @State private var loadedAccountBodies: [String: String] = [:]
    @State private var loadingAccountBodySlug: String? = nil

    @State private var hoveredRowId: String? = nil

    #if os(macOS)
    @State private var hostWindow = MorphWeakWindowBox()
    @State private var keyMonitor: Any? = nil
    #endif

    private var existingSlugs: Set<String> {
        Set(state.accountSkills.map(\.effectiveSlug))
    }

    private var hasActiveSearch: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var filteredAccountSkills: [CodeSkillItem] {
        CodeSkillBrowser.filterAccountSkills(state.accountSkills, query: searchText)
    }

    private var selectedAccountSkill: CodeSkillItem? {
        guard case .account(let slug) = selection else { return nil }
        return state.accountSkills.first(where: { $0.effectiveSlug == slug })
    }

    var body: some View {
        Group {
            if isTwoColumn {
                GeometryReader { proxy in
                    let masterWidth = min(232, max(192, proxy.size.width * 0.35))
                    HStack(spacing: 0) {
                        masterPane
                            .frame(width: masterWidth)
                            .frame(maxHeight: .infinity)
                        Rectangle()
                            .fill(AnymorphColor.strokeLight)
                            .frame(width: 1)
                            .frame(maxHeight: .infinity)
                        detailPane
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            } else {
                compactBody
            }
        }
        .background(AnymorphColor.bgBase)
        #if os(macOS)
        .background(MorphWindowReader(box: hostWindow))
        .onAppear {
            installKeyMonitor()
        }
        #endif
        .onDisappear {
            isEditing = false
            #if os(macOS)
            removeKeyMonitor()
            #endif
        }
        .task {
            if isTwoColumn {
                reconcileSelectionIfNeeded()
            }
            await state.refreshAccountSkills()
            if isTwoColumn {
                reconcileSelectionIfNeeded()
            }
            loadDetailForCurrentSelectionIfNeeded()
        }
        .onChange(of: state.accountSkills) { _, _ in
            handleSkillListChange()
        }
        .onChange(of: selection) { _, _ in
            loadDetailForCurrentSelectionIfNeeded()
        }
        .onChange(of: isEditingDraft) { _, editing in
            isEditing = editing
        }
        .morphDialog(item: $pendingDeleteSkill) { skill in
            let slug = skill.effectiveSlug
            return MorphDialogContent(
                title: L("Delete skill?"),
                message: L("Remove /%@ from this Mac?", slug),
                confirmTitle: L("Delete"),
                isDestructive: true
            ) { _ in
                await performDeleteAccountSkill(skill)
            }
        }
        .morphDialog(item: $pendingDiscardAction) { pending in
            MorphDialogContent(
                title: L("Discard unsaved changes?"),
                message: L("Your edits to this skill haven't been saved yet."),
                confirmTitle: L("Discard"),
                cancelTitle: L("Keep Editing"),
                isDestructive: true
            ) { _ in
                pending.apply()
            }
        }
    }

    // MARK: - Compact (iPhone) Layout

    @ViewBuilder
    private var compactBody: some View {
        if selection != nil || isEditingDraft {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Button {
                        requestSelect(nil)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 12, weight: .semibold))
                            Text(L("Skills"))
                                .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgSecondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                AnymorphDivider()

                detailPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            masterPane
        }
    }

    // MARK: - Master Pane

    private var masterPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            masterHeader
            masterSearchBar

            AnymorphDivider()

            ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if hasActiveSearch && filteredAccountSkills.isEmpty && selection != .newSkill {
                            MorphEmptyState(
                                symbol: "magnifyingglass",
                                title: L("No matching skills"),
                                detail: L("Try a different search term.")
                            )
                            .padding(.top, 36)
                        } else {
                            if !hasActiveSearch || !filteredAccountSkills.isEmpty || selection == .newSkill {
                                accountSectionHeader
                                accountSectionRows
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 10)
                }
                .onChange(of: selection) { _, newSelection in
                    guard let newSelection else { return }
                    withAnimation(AnymorphMotion.fast) {
                        scrollProxy.scrollTo(newSelection)
                    }
                }
            }
        }
        .background(AnymorphColor.bgBase)
    }

    @ViewBuilder
    private var masterHeader: some View {
        if isTwoColumn {
            HStack(spacing: 6) {
                Text(L("Skills"))
                    .anymorphText(.subhead, weight: .strong, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                refreshButton
                newSkillButton
            }
            .padding(.horizontal, 12)
            .padding(.top, 14)
            .padding(.bottom, 8)
        }
    }

    private var masterSearchBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 4) {
                AnymorphTextField(
                    L("Search skills"),
                    text: $searchText,
                    leadingSystemImage: "magnifyingglass",
                    appearance: .filled
                )
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                    .accessibilityLabel(L("Clear"))
                }
            }
            if !isTwoColumn {
                refreshButton
                newSkillButton
            }
        }
        .padding(.horizontal, isTwoColumn ? 10 : 12)
        .padding(.top, isTwoColumn ? 0 : 10)
        .padding(.bottom, 10)
    }

    private var refreshButton: some View {
        Button {
            Task { await refreshAllSkills() }
        } label: {
            Image(systemName: "arrow.clockwise")
        }
        .morphRound(diameter: 26)
        .disabled(state.isLoadingAccountSkills)
        .help(L("Refresh"))
        .accessibilityLabel(L("Refresh"))
    }

    private var newSkillButton: some View {
        Button {
            requestCreateNewSkill()
        } label: {
            Image(systemName: "plus")
        }
        .morphRound(diameter: 26)
        .disabled(isSaving || isDeleting)
        .help(L("New Skill"))
        .accessibilityLabel(L("New Skill"))
    }

    private var accountSectionHeader: some View {
        HStack(spacing: 6) {
            Text(L("Account Skills"))
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                .lineLimit(1)
            Text("\(filteredAccountSkills.count)")
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, tabular: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.top, 2)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private var accountSectionRows: some View {
        if selection == .newSkill {
            let draftSlug = isEditingDraft ? editorDraft.trimmedSlug : ""
            let rowTitle = draftSlug.isEmpty ? L("New Skill") : "/\(draftSlug)"
            skillListRowContainer(
                rowId: "new-skill",
                isSelected: true
            ) {
                requestCreateNewSkill()
            } content: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(rowTitle)
                            .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(AnymorphColor.fgTertiary)
                    }
                    Text(L("New Account Skill"))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(1)
                }
            }
            .id(CodeSkillSelection.newSkill)
        }

        if state.isLoadingAccountSkills && state.accountSkills.isEmpty {
            Text(L("Loading account skills"))
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
        } else if state.accountSkills.isEmpty && selection != .newSkill {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("No account skills yet"))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                Button(L("New Skill")) {
                    requestCreateNewSkill()
                }
                .anymorphButton(size: .inline, appearance: .secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        } else {
            ForEach(filteredAccountSkills) { skill in
                let slug = skill.effectiveSlug
                let itemSelection = CodeSkillSelection.account(slug: slug)
                skillListRowContainer(
                    rowId: "account:\(slug)",
                    isSelected: selection == itemSelection
                ) {
                    requestSelect(itemSelection)
                } content: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text("/\(slug)")
                                .anymorphText(.callout, weight: .base, color: AnymorphColor.fgPrimary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if skill.isAutoInvokeEnabled {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(AnymorphColor.fgTertiary)
                                    .help(L("Auto-invoke"))
                                    .accessibilityLabel(L("Auto-invoke"))
                            }
                        }
                        Text(skill.description.isEmpty ? L("No description") : skill.description)
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                            .lineLimit(1)
                    }
                }
                .id(itemSelection)
            }
        }
    }

    private func skillListRowContainer<Content: View>(
        rowId: String,
        isSelected: Bool,
        action: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let isHovered = hoveredRowId == rowId
        return Button(action: action) {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                        .fill(
                            isSelected
                                ? AnymorphColor.bgSelected
                                : (isHovered ? AnymorphColor.bgHover : Color.clear)
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoveredRowId = rowId
            } else if hoveredRowId == rowId {
                hoveredRowId = nil
            }
        }
    }

    // MARK: - Detail Pane (Reading & In-Place Editing)

    @ViewBuilder
    private var detailPane: some View {
        if isEditingDraft {
            MorphSkillInlineEditorPane(
                draft: $editorDraft,
                existingSlugs: existingSlugs,
                isSaving: isSaving,
                reservesCloseButtonSpace: isTwoColumn,
                onCancel: { requestCancelEditing() },
                onSave: { saveCurrentDraft() }
            )
            .id(editorDraft.isNew ? "new" : "edit:\(editorDraft.originalSlug)")
        } else if let accountSkill = selectedAccountSkill {
            accountSkillDetailView(accountSkill)
        } else {
            emptyDetailView
        }
    }

    private func accountSkillDetailView(_ skill: CodeSkillItem) -> some View {
        let slug = skill.effectiveSlug
        let isTogglingAuto = state.togglingSkillAutoInvokeSlugs.contains(slug)
        let isBusy = isDeleting || isTogglingAuto
        let resolvedBody = skill.body ?? loadedAccountBodies[slug]
        let isLoadingBody = resolvedBody == nil && loadingAccountBodySlug == slug

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("/\(slug)")
                        .anymorphText(.subhead, weight: .strong, color: AnymorphColor.fgPrimary, monospaced: true)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("skills/\(slug)/SKILL.md")
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Button(L("Edit")) {
                    beginEditingAccountSkill(skill)
                }
                .anymorphButton(size: .inline, appearance: .secondary)
                .disabled(isBusy)

                Button {
                    pendingDeleteSkill = skill
                } label: {
                    Image(systemName: "trash")
                }
                .morphRound(diameter: 26)
                .disabled(isBusy)
                .help(L("Remove"))
                .accessibilityLabel(L("Remove %@", slug))
            }
            .padding(.leading, 20)
            .padding(.trailing, isTwoColumn ? 52 : 16)
            .padding(.vertical, 10)
            .frame(minHeight: 56)

            AnymorphDivider()

            accountSkillControlStrip(
                slug: slug,
                autoInvoke: Binding(
                    get: { skill.isAutoInvokeEnabled },
                    set: { newValue in
                        Task { _ = await state.setAccountSkillAutoInvoke(slug: slug, autoInvoke: newValue) }
                    }
                ),
                disabled: isBusy
            )

            AnymorphDivider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !skill.description.isEmpty {
                        Text(skill.description)
                            .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgSecondary)
                            .textSelection(.enabled)
                        if let resolvedBody, !resolvedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            AnymorphDivider()
                        }
                    }

                    if isLoadingBody {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(L("Loading"))
                                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                        }
                        .padding(.top, 12)
                    } else if let resolvedBody, !resolvedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        MorphMarkdownText(resolvedBody)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text(L("No instructions yet."))
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                            .padding(.top, 4)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(AnymorphColor.bgBase)
    }

    private func accountSkillControlStrip(
        slug: String,
        autoInvoke: Binding<Bool>,
        disabled: Bool
    ) -> some View {
        HStack(spacing: 8) {
            Text(L("Auto-invoke"))
                .anymorphText(
                    .footnote,
                    weight: .emphasis,
                    color: autoInvoke.wrappedValue ? AnymorphColor.fgPrimary : AnymorphColor.fgSecondary
                )
                .fixedSize()
            Toggle(L("Auto-invoke /%@", slug), isOn: autoInvoke)
                .toggleStyle(AnymorphSwitchStyle())
                .labelsHidden()
                .disabled(disabled)
                .accessibilityLabel(L("Auto-invoke /%@", slug))
            Spacer(minLength: 0)
        }
        .help(L("Allow agents to trigger this skill automatically when relevant. When off, invoke it explicitly with /slug."))
        .padding(.horizontal, 20)
        .padding(.vertical, 9)
        .background(AnymorphColor.bgSubtle)
    }

    private var emptyDetailView: some View {
        let hasAny = !state.accountSkills.isEmpty
        return VStack(spacing: 14) {
            MorphEmptyState(
                symbol: "book.closed",
                title: hasAny ? L("Select a skill") : L("No account skills yet"),
                detail: hasAny
                    ? L("Select a skill from the list to view or edit its instructions.")
                    : L("Create a skill to use as a /command in Code.")
            )
            Button(L("New Skill")) {
                requestCreateNewSkill()
            }
            .anymorphButton(size: .md, appearance: .solid)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AnymorphColor.bgBase)
    }

    // MARK: - Selection, Editing & Data Actions

    private func reconcileSelectionIfNeeded() {
        guard !isEditingDraft else { return }
        selection = CodeSkillBrowser.reconcileSelection(
            selection,
            accountSkills: state.accountSkills
        )
    }

    private func handleSkillListChange() {
        if isTwoColumn {
            reconcileSelectionIfNeeded()
        } else if !isEditingDraft, let current = selection {
            switch current {
            case .account(let slug):
                if !state.accountSkills.contains(where: { $0.effectiveSlug == slug }) {
                    selection = nil
                }
            case .newSkill:
                break
            }
        }
    }

    private func guardUnsavedChanges(then action: @escaping @MainActor () -> Void) {
        if isEditingDraft, editorDraft.hasUnsavedChanges {
            pendingDiscardAction = PendingSkillDiscardAction(apply: action)
        } else {
            action()
        }
    }

    private func requestSelect(_ target: CodeSkillSelection?) {
        if target == selection && !isEditingDraft {
            return
        }
        guardUnsavedChanges {
            isEditingDraft = false
            selection = target
        }
    }

    private func requestCreateNewSkill() {
        if selection == .newSkill, isEditingDraft, editorDraft.isNew {
            return
        }
        guardUnsavedChanges {
            selection = .newSkill
            editorDraft = .new()
            isEditingDraft = true
        }
    }

    private func requestCancelEditing() {
        guard isEditingDraft else { return }
        let wasNew = editorDraft.isNew
        guardUnsavedChanges {
            isEditingDraft = false
            if wasNew {
                if isTwoColumn {
                    selection = CodeSkillBrowser.reconcileSelection(
                        nil,
                        accountSkills: filteredAccountSkills
                    )
                } else {
                    selection = nil
                }
            }
        }
    }

    private func beginEditingAccountSkill(_ skill: CodeSkillItem) {
        let slug = skill.effectiveSlug
        if let body = skill.body ?? loadedAccountBodies[slug] {
            editorDraft = .editing(
                slug: slug,
                description: skill.description,
                body: body,
                shared: false,
                autoInvoke: skill.isAutoInvokeEnabled
            )
            isEditingDraft = true
            return
        }
        loadingAccountBodySlug = slug
        Task {
            defer {
                if loadingAccountBodySlug == slug {
                    loadingAccountBodySlug = nil
                }
            }
            do {
                let detail = try await state.loadCodeSkillDetail(slug: slug)
                loadedAccountBodies[detail.slug] = detail.body
                if selection == .account(slug: slug) {
                    editorDraft = .editing(
                        slug: detail.slug,
                        description: detail.description,
                        body: detail.body,
                        shared: false,
                        autoInvoke: detail.isAutoInvokeEnabled
                    )
                    isEditingDraft = true
                }
            } catch {
                state.showError(L("Couldn't load skill. %@", error.localizedDescription))
            }
        }
    }

    private func saveCurrentDraft() {
        guard isEditingDraft, editorDraft.canSave, !isSaving else { return }
        let draft = editorDraft
        isSaving = true
        Task {
            defer { isSaving = false }
            let saved = await state.saveAccountSkill(
                slug: draft.trimmedSlug,
                description: draft.description,
                body: draft.body,
                autoInvoke: draft.autoInvoke
            )
            if let saved {
                loadedAccountBodies[saved.slug] = saved.body
                isEditingDraft = false
                if !searchText.isEmpty && CodeSkillBrowser.filterAccountSkills([saved.asItem], query: searchText).isEmpty {
                    searchText = ""
                }
                selection = .account(slug: saved.slug)
            }
        }
    }

    private func performDeleteAccountSkill(_ skill: CodeSkillItem) async {
        let slug = skill.effectiveSlug
        let previousIndex = filteredAccountSkills.firstIndex(where: { $0.effectiveSlug == slug })
        isDeleting = true
        defer { isDeleting = false }
        let deleted = await state.deleteAccountSkill(slug: slug)
        guard deleted else { return }
        loadedAccountBodies.removeValue(forKey: slug)
        if isEditingDraft, editorDraft.originalSlug == slug {
            isEditingDraft = false
        }
        if isTwoColumn {
            selection = CodeSkillBrowser.nextSelectionAfterDelete(
                remainingAccountSkills: filteredAccountSkills,
                previousIndex: previousIndex
            )
        } else {
            selection = nil
        }
    }

    private func refreshAllSkills() async {
        loadedAccountBodies.removeAll()
        await state.refreshAccountSkills()
        if isTwoColumn {
            reconcileSelectionIfNeeded()
        }
        loadDetailForCurrentSelectionIfNeeded(force: true)
    }

    private func loadDetailForCurrentSelectionIfNeeded(force: Bool = false) {
        switch selection {
        case .account(let slug):
            ensureAccountSkillBodyLoaded(slug: slug, force: force)
        case .newSkill, nil:
            break
        }
    }

    private func ensureAccountSkillBodyLoaded(slug: String, force: Bool = false) {
        if !force {
            if let existing = state.accountSkills.first(where: { $0.effectiveSlug == slug }), existing.body != nil {
                return
            }
            if loadedAccountBodies[slug] != nil {
                return
            }
        }
        guard loadingAccountBodySlug != slug else { return }
        loadingAccountBodySlug = slug
        Task {
            defer {
                if loadingAccountBodySlug == slug {
                    loadingAccountBodySlug = nil
                }
            }
            if let detail = try? await state.loadCodeSkillDetail(slug: slug) {
                loadedAccountBodies[detail.slug] = detail.body
            }
        }
    }

    // MARK: - macOS Keyboard Navigation & Shortcuts

    #if os(macOS)
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let window = hostWindow.window,
                  event.window === window,
                  window.attachedSheet == nil,
                  state.isSettingsPresented,
                  state.settingsSection == .skills,
                  !state.isCommandPalettePresented,
                  !MorphOverlayKeyState.shared.isActive,
                  !MorphDropdownStack.shared.isOpen else {
                return event
            }
            let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
            let firstTextView = window.firstResponder as? NSTextView
            if firstTextView?.hasMarkedText() == true {
                return event
            }

            if event.keyCode == 53, mods.isEmpty, isEditingDraft {
                requestCancelEditing()
                return nil
            }

            if event.charactersIgnoringModifiers?.lowercased() == "s", mods == .command, isEditingDraft {
                if editorDraft.canSave && !isSaving {
                    saveCurrentDraft()
                }
                return nil
            }

            if (event.keyCode == 126 || event.keyCode == 125), mods.isEmpty, !isEditingDraft, firstTextView == nil {
                let delta = event.keyCode == 125 ? 1 : -1
                if let next = CodeSkillBrowser.stepSelection(
                    from: selection,
                    delta: delta,
                    accountSkills: filteredAccountSkills
                ) {
                    selection = next
                }
                return nil
            }

            return event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
    }
    #endif
}

// MARK: - In-Place Skill Editor Pane

private struct MorphSkillInlineEditorPane: View {
    @Binding var draft: CodeSkillEditorDraft
    let existingSlugs: Set<String>
    let isSaving: Bool
    let reservesCloseButtonSpace: Bool
    let onCancel: () -> Void
    let onSave: () -> Void

    private var willOverwriteExisting: Bool {
        draft.willOverwriteExisting(in: existingSlugs)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            editorHeader
            AnymorphDivider()
            editorControlsStrip
            AnymorphDivider()

            VStack(alignment: .leading, spacing: 12) {
                if draft.isNew {
                    slugInputSection
                }
                descriptionInputSection
                instructionsInputSection
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            AnymorphDivider()
            editorFooter
        }
        .background(AnymorphColor.bgBase)
    }

    private var editorHeader: some View {
        HStack(alignment: .center, spacing: 8) {
            if draft.isNew {
                Text(L("New Skill"))
                    .anymorphText(.subhead, weight: .strong, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
                if !draft.trimmedSlug.isEmpty {
                    AnymorphBadge("/\(draft.trimmedSlug)")
                }
            } else {
                Text("/\(draft.originalSlug)")
                    .anymorphText(.subhead, weight: .strong, color: AnymorphColor.fgPrimary, monospaced: true)
                    .lineLimit(1)
                    .truncationMode(.middle)
                AnymorphBadge(L("Editing"))
            }
            Spacer(minLength: 8)
            Button(L("Cancel")) {
                onCancel()
            }
            .anymorphButton(size: .inline, appearance: .ghost)
            .disabled(isSaving)

            Button(isSaving ? L("Saving…") : L("Save")) {
                onSave()
            }
            .anymorphButton(size: .inline, appearance: .solid)
            .disabled(!draft.canSave || isSaving)
            .keyboardShortcut("s", modifiers: .command)
        }
        .padding(.leading, 20)
        .padding(.trailing, reservesCloseButtonSpace ? 52 : 16)
        .padding(.vertical, 10)
        .frame(minHeight: 56)
    }

    private var editorControlsStrip: some View {
        HStack(spacing: 8) {
            Text(L("Auto-invoke"))
                .anymorphText(
                    .footnote,
                    weight: .emphasis,
                    color: draft.autoInvoke ? AnymorphColor.fgPrimary : AnymorphColor.fgSecondary
                )
                .fixedSize()
            Toggle(L("Auto-invoke"), isOn: $draft.autoInvoke)
                .toggleStyle(AnymorphSwitchStyle())
                .labelsHidden()
                .disabled(isSaving)
            Spacer(minLength: 0)
        }
        .help(L("Allow agents to trigger this skill automatically when relevant. When off, invoke it explicitly with /slug."))
        .padding(.horizontal, 20)
        .padding(.vertical, 9)
        .background(AnymorphColor.bgSubtle)
    }

    private var slugInputSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("Skill Name"))
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
            TextField("deploy-check", text: $draft.slug)
                .textFieldStyle(.plain)
                .font(AnymorphFonts.font(.footnote, weight: .base, monospaced: true))
                .foregroundStyle(AnymorphColor.fgPrimary)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                        .fill(AnymorphColor.bgBase)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                        .strokeBorder(
                            !draft.trimmedSlug.isEmpty && !draft.isSlugValid ? AnymorphColor.statusError : AnymorphColor.strokeBase,
                            lineWidth: 1
                        )
                )
            if willOverwriteExisting {
                Text(L("A skill with this name already exists and will be overwritten."))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.caution)
            } else {
                Text(L("Use lowercase letters, numbers, and hyphens (e.g. deploy-check)."))
                    .anymorphText(
                        .caption,
                        weight: .base,
                        color: !draft.trimmedSlug.isEmpty && !draft.isSlugValid ? AnymorphColor.statusError : AnymorphColor.fgTertiary
                    )
            }
        }
    }

    private var descriptionInputSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("Description"))
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
            TextField(L("Short one-line description for / menu and agent routing"), text: $draft.description)
                .textFieldStyle(.plain)
                .font(AnymorphFonts.font(.footnote, weight: .base))
                .foregroundStyle(AnymorphColor.fgPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                        .fill(AnymorphColor.bgBase)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                        .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
                )
        }
    }

    private var instructionsInputSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("Instructions (Markdown)"))
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
            ZStack(alignment: .topLeading) {
                TextEditor(text: $draft.body)
                    .font(AnymorphFonts.font(.footnote, weight: .base, monospaced: true))
                    .foregroundStyle(AnymorphColor.fgPrimary)
                    .scrollContentBackground(.hidden)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .padding(8)
                    .frame(maxWidth: .infinity, minHeight: 160, maxHeight: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                            .fill(AnymorphColor.bgBase)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                            .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
                    )
                if draft.body.isEmpty {
                    Text(L("Write the step-by-step instructions the agent should follow when this skill runs."))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 14)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var editorFooter: some View {
        HStack(spacing: 8) {
            Text(L("Saved locally in ~/.morph-code/skills."))
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                .lineLimit(1)
            Spacer(minLength: 8)
            if draft.hasUnsavedChanges {
                Text(L("Unsaved changes"))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
            }
            #if os(macOS)
            Text("⌘S")
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, monospaced: true)
            #endif
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }
}
