import SwiftUI
import MorphCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// A workflow picked in 예약됨: its card, its webhook URL, the questions its runs are waiting on, its steps, and its
/// latest runs.
struct CodeWorkflowDetail: View {
    @Bindable var state: MorphAppState
    let workflow: CodeWorkflowDefinition
    let topInset: CGFloat
    /// The workflow waiting for the member to confirm its deletion.
    @State private var workflowPendingDelete: CodeWorkflowDefinition?
    @State private var isTriggering = false
    /// The choice picked for each waiting run, by run id.
    @State private var signalChoices: [String: String] = [:]
    /// The reason typed for each waiting run, by run id.
    @State private var signalReasons: [String: String] = [:]
    @State private var submittingRunIds: Set<String> = []

    /// Runs the history shows.
    private static let shownRuns = 10

    private var runs: [CodeWorkflowRun] {
        state.codeWorkflowRuns(for: workflow.id).sorted { $0.createdAt > $1.createdAt }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                if workflow.triggerType == .webhook {
                    webhookGroup
                }
                needsInputSection
                stepsGroup
                historyGroup
            }
            .frame(maxWidth: MorphCodeWorkspaceView.columnWidth, alignment: .leading)
            .padding(.horizontal, MorphCodeWorkspaceView.horizontalPadding)
            .padding(.top, 24 + topInset)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity)
        }
        .contentMargins(.top, topInset, for: .scrollIndicators)
        .background(AnymorphColor.bgBase)
        .codeWorkflowDeleteDialog(state: state, item: $workflowPendingDelete)
    }

    // MARK: Header

    private var triggerLabel: String? {
        switch workflow.triggerType {
        case .webhook: return L("Webhook")
        case .manual: return L("Manual")
        }
    }

    private var projectName: String? {
        state.codeProjects.first { $0.id == workflow.projectId }?.name
    }

    private var subtitle: String {
        [triggerLabel, projectName, workflow.enabled ? nil : L("Off")].compactMap { $0 }.joined(separator: " · ")
    }

    private var header: some View {
        AnymorphCard(.chat) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: workflow.triggerType == .webhook ? "bolt" : "arrow.triangle.branch")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(workflow.name)
                            .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
                            .lineLimit(1)
                        if !subtitle.isEmpty {
                            Text(subtitle)
                                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    menu
                }
                let description = workflow.description.trimmingCharacters(in: .whitespacesAndNewlines)
                if !description.isEmpty {
                    Text(description)
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 6) {
                    Button(L("Edit")) {
                        state.editCodeWorkflow(workflow)
                    }
                    .morphPill(.secondary)
                    Button(L("Run Now")) {
                        isTriggering = true
                        Task {
                            await state.triggerCodeWorkflow(workflow)
                            isTriggering = false
                        }
                    }
                    .morphPill(.primary)
                    .disabled(isTriggering)
                    Spacer(minLength: 0)
                }
            }
            .padding(14)
        }
    }

    private var menu: some View {
        Menu {
            CodeWorkflowMenuItems(state: state, workflow: workflow) {
                workflowPendingDelete = workflow
            }
        } label: {
            MorphMoreMenuLabel()
        }
        .morphNativeMenuButton(name: "code-workflow-actions")
        .fixedSize()
        .accessibilityLabel(L("Workflow Menu"))
    }

    private func rotateToken() {
        Task { await state.rotateCodeWorkflowHook(workflow) }
    }

    // MARK: Webhook

    private var webhookGroup: some View {
        let url = state.codeWorkflowWebhookURL(for: workflow)
        return MorphSettingsGroup(
            L("Webhook URL"),
            footnote: L("POST to this URL to start a run. Rotating the token stops previous URLs from working.")
        ) {
            VStack(alignment: .leading, spacing: 10) {
                if let url {
                    Text(url)
                        .font(AnymorphFonts.font(.footnote, weight: .base, monospaced: true))
                        .foregroundStyle(AnymorphColor.fgPrimary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(L("The webhook URL is not available yet."))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                }
                HStack(spacing: 6) {
                    Button(L("Copy Webhook URL")) {
                        guard let url else { return }
                        copyToClipboard(url)
                        state.showInfo(L("Webhook URL copied."))
                    }
                    .morphPill(.secondary)
                    .disabled(url == nil)
                    Button(L("Rotate Token")) {
                        rotateToken()
                    }
                    .morphPill(.plain)
                    .disabled(state.codeWorkflowsRotatingToken.contains(workflow.id))
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    private func copyToClipboard(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }

    // MARK: Needs Input

    @ViewBuilder
    private var needsInputSection: some View {
        let waiting = runs.filter(\.needsInput)
        if !waiting.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("Needs Input"))
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgTertiary)
                    .padding(.horizontal, 4)
                ForEach(waiting) { run in
                    if let ask = run.pendingAsk {
                        askCard(run, ask: ask)
                    }
                }
            }
        }
    }

    private func reasonBinding(_ run: CodeWorkflowRun) -> Binding<String> {
        Binding {
            signalReasons[run.id] ?? ""
        } set: { value in
            signalReasons[run.id] = value
        }
    }

    private func canSubmit(_ run: CodeWorkflowRun, ask: CodeWorkflowPendingAsk) -> Bool {
        guard !submittingRunIds.contains(run.id) else { return false }
        if !ask.choices.isEmpty && signalChoices[run.id] == nil { return false }
        let reason = (signalReasons[run.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if ask.requireReason && reason.isEmpty { return false }
        return true
    }

    private func askCard(_ run: CodeWorkflowRun, ask: CodeWorkflowPendingAsk) -> some View {
        let selected = signalChoices[run.id]
        return AnymorphCard(.chat) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: "hand.raised")
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(AnymorphColor.fgTertiary)
                        Text(L("Waiting for your input"))
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        if let time = MorphCodeScheduledView.runTime(ask.askedAt.isEmpty ? run.updatedAt : ask.askedAt) {
                            Text("· \(time)")
                                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                        }
                    }
                    Text(ask.title)
                        .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    let detail = ask.detail.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !detail.isEmpty {
                        Text(detail)
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !ask.choices.isEmpty {
                    MorphFlowLayout(spacing: 6, lineSpacing: 6) {
                        ForEach(ask.choices, id: \.self) { choice in
                            let isSelected = selected == choice
                            Button(choice) {
                                signalChoices[run.id] = isSelected ? nil : choice
                            }
                            .morphPill(isSelected ? .primary : .secondary)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                }
                AnymorphTextField(
                    ask.requireReason ? L("Reason (required)") : L("Reason (optional)"),
                    text: reasonBinding(run)
                )
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    Button(L("Cancel")) {
                        Task { await state.cancelCodeWorkflowRun(run) }
                    }
                    .morphPill(.plain)
                    .disabled(submittingRunIds.contains(run.id))
                    Button(L("Submit Answer")) {
                        submit(run)
                    }
                    .morphPill(.primary)
                    .disabled(!canSubmit(run, ask: ask))
                }
            }
            .padding(14)
        }
    }

    private func submit(_ run: CodeWorkflowRun) {
        let choice = signalChoices[run.id]
        let reason = (signalReasons[run.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        submittingRunIds.insert(run.id)
        Task {
            let accepted = await state.signalCodeWorkflowRun(run, choice: choice, reason: reason.isEmpty ? nil : reason)
            submittingRunIds.remove(run.id)
            if accepted {
                signalChoices[run.id] = nil
                signalReasons[run.id] = nil
            }
        }
    }

    // MARK: Steps

    private static func kindLabel(_ kind: CodeWorkflowStepKind) -> String {
        switch kind {
        case .prompt: return L("Prompt Step")
        case .ask: return L("Ask Step")
        }
    }

    private var stepsGroup: some View {
        MorphSettingsGroup(L("Steps")) {
            if workflow.steps.isEmpty {
                Text(L("No steps."))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            } else {
                ForEach(Array(workflow.steps.enumerated()), id: \.element.id) { index, step in
                    stepRow(step, index: index)
                }
            }
        }
    }

    private func stepRow(_ step: CodeWorkflowStep, index: Int) -> some View {
        let name = step.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let snippet = (step.kind == .prompt ? step.prompt : step.questionTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(index + 1).")
                .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgTertiary, tabular: true)
                .frame(minWidth: 18, alignment: .trailing)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.kindLabel(step.kind))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                if !name.isEmpty {
                    Text(name)
                        .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                        .lineLimit(1)
                }
                if !snippet.isEmpty {
                    Text(snippet)
                        .anymorphText(.footnote, weight: .base, color: name.isEmpty ? AnymorphColor.fgPrimary : AnymorphColor.fgSecondary)
                        .lineLimit(2)
                }
                if step.kind == .ask, !step.choices.isEmpty {
                    Text(step.choices.joined(separator: " / "))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    // MARK: Run History

    private static func statusLabel(_ status: CodeWorkflowRunStatus) -> (icon: String, text: String) {
        switch status {
        case .queued: return ("clock", L("Queued"))
        case .running: return ("play.circle", L("Running"))
        case .waitingInput: return ("hand.raised", L("Needs Input"))
        case .completed: return ("checkmark.circle", L("Completed"))
        case .failed: return ("exclamationmark.triangle", L("Failed"))
        case .cancelled: return ("xmark.circle", L("Cancelled"))
        }
    }

    private var historyGroup: some View {
        let shown = Array(runs.prefix(Self.shownRuns))
        return MorphSettingsGroup(L("Run History")) {
            if shown.isEmpty {
                Text(L("No runs yet."))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            } else {
                ForEach(shown) { run in
                    runRow(run)
                }
            }
        }
    }

    private func progress(_ run: CodeWorkflowRun) -> String? {
        let total = max(workflow.steps.count, run.stepStates.count)
        guard total > 0 else { return nil }
        let current = run.status == .completed ? total : min(max(run.currentStepIndex + 1, 1), total)
        return L("Step %@ of %@", String(current), String(total))
    }

    private func runRow(_ run: CodeWorkflowRun) -> some View {
        let status = Self.statusLabel(run.status)
        let time = MorphCodeScheduledView.runTime(run.createdAt)
        let error = run.error.trimmingCharacters(in: .whitespacesAndNewlines)
        let info = VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Image(systemName: status.icon)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                    .frame(width: 16)
                Text(status.text)
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
                if let progress = progress(run) {
                    Text(progress)
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                        .lineLimit(1)
                }
            }
            if let time {
                Text(time)
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                    .padding(.leading, 24)
            }
            if !error.isEmpty {
                Text(error)
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 24)
            }
        }
        let actions = runActions(run)
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 10) {
                info
                Spacer(minLength: 8)
                actions
            }
            VStack(alignment: .leading, spacing: 8) {
                info
                actions
                    .padding(.leading, 24)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .accessibilityElement(children: .contain)
    }

    private func runActions(_ run: CodeWorkflowRun) -> some View {
        HStack(spacing: 4) {
            if !run.threadId.isEmpty {
                Button(L("Open Thread")) {
                    Task { await state.openCodeWorkflowRunThread(run) }
                }
                .morphPill(.plain)
            }
            if run.status == .queued {
                Button(L("Resume")) {
                    Task { await state.resumeCodeWorkflowRun(run) }
                }
                .morphPill(.plain)
            }
            if run.status == .queued || run.status == .running {
                Button(L("Cancel")) {
                    Task { await state.cancelCodeWorkflowRun(run) }
                }
                .morphPill(.plain)
            }
        }
        .fixedSize()
    }
}

/// The workflow editor: its name, the cloud project it runs in, how it starts, and its ordered steps.
struct CodeWorkflowEditorSheet: View {
    @Bindable var state: MorphAppState
    let draft: CodeWorkflowDraft
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var description: String
    @State private var projectId: String
    @State private var triggerType: CodeWorkflowTriggerType
    @State private var steps: [EditableStep]
    @State private var isSaving = false

    /// One step as the editor changes it. Fields of the other kind are kept so switching back loses nothing.
    private struct EditableStep: Identifiable {
        var id: String
        var name: String
        var kind: CodeWorkflowStepKind
        var prompt: String
        var questionTitle: String
        var questionDetail: String
        var choicesCSV: String
        var requireReason: Bool

        init(kind: CodeWorkflowStepKind) {
            id = "step-" + UUID().uuidString.prefix(8).lowercased()
            name = ""
            self.kind = kind
            prompt = ""
            questionTitle = ""
            questionDetail = ""
            choicesCSV = ""
            requireReason = false
        }

        init(_ step: CodeWorkflowStep) {
            id = step.id
            name = step.name
            kind = step.kind
            prompt = step.prompt
            questionTitle = step.questionTitle
            questionDetail = step.questionDetail
            choicesCSV = step.choices.joined(separator: ", ")
            requireReason = step.requireReason
        }

        var choices: [String] {
            choicesCSV
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        var isValid: Bool {
            switch kind {
            case .prompt: return !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .ask: return !questionTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
    }

    init(state: MorphAppState, draft: CodeWorkflowDraft) {
        self.state = state
        self.draft = draft
        let existing = draft.existing
        let defaultProject = state.codeFolderProjects.first?.id ?? ""
        _name = State(initialValue: existing?.name ?? "")
        _description = State(initialValue: existing?.description ?? "")
        _projectId = State(initialValue: existing?.projectId ?? defaultProject)
        _triggerType = State(initialValue: existing?.triggerType ?? .webhook)
        let initialSteps = existing?.steps.map { EditableStep($0) } ?? []
        _steps = State(initialValue: initialSteps.isEmpty ? [EditableStep(kind: .prompt)] : initialSteps)
    }

    private var projects: [CodeProject] {
        state.codeFolderProjects
    }

    private var projectName: String {
        state.codeProjects.first { $0.id == projectId }?.name ?? L("No Project")
    }

    private var canSave: Bool {
        !isSaving
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !projectId.isEmpty
            && !steps.isEmpty
            && steps.allSatisfy(\.isValid)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(draft.existing == nil ? L("New Workflow") : L("Edit Workflow"))
                        .anymorphText(.headline, weight: .strong, color: AnymorphColor.fgPrimary)
                    VStack(alignment: .leading, spacing: 8) {
                        AnymorphTextField(L("Workflow Name"), text: $name)
                        AnymorphTextField(L("Description"), text: $description)
                    }
                    setupGroup
                    stepsSection
                }
                .padding(20)
            }
            AnymorphDivider()
            HStack(spacing: 6) {
                Spacer()
                Button(L("Cancel")) { dismiss() }
                    .morphPill(.plain)
                    .keyboardShortcut(.cancelAction)
                Button(L("Save"), action: save)
                    .morphPill(.primary)
                    .disabled(!canSave || isSaving)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        #if os(macOS)
        .frame(width: 560, height: 640)
        #endif
        .background(AnymorphColor.bgBase)
    }

    private var triggerFootnote: String {
        switch triggerType {
        case .webhook:
            return draft.existing?.triggerType == .webhook
                ? L("Starts when a POST arrives at the workflow's webhook URL.")
                : L("A webhook URL is created after saving.")
        case .manual:
            return L("Starts only when you run it.")
        }
    }

    private var setupGroup: some View {
        MorphSettingsGroup(L("Run Location"), footnote: triggerFootnote) {
            MorphSettingsRow(L("Project")) {
                EmptyView()
            } trailing: {
                MorphPopupButton(projectName, menuWidth: 240) {
                    ForEach(projects) { project in
                        MorphMenuItem(project.name, isSelected: project.id == projectId, id: project.id) {
                            projectId = project.id
                        }
                    }
                }
            }
            MorphSettingsRow(L("Trigger")) {
                EmptyView()
            } trailing: {
                HStack(spacing: 6) {
                    triggerPill(.webhook, title: L("Webhook"))
                    triggerPill(.manual, title: L("Manual"))
                }
            }
        }
    }

    private func triggerPill(_ type: CodeWorkflowTriggerType, title: String) -> some View {
        let isSelected = triggerType == type
        return Button(title) {
            triggerType = type
        }
        .morphPill(isSelected ? .primary : .secondary)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: Steps

    private static func kindLabel(_ kind: CodeWorkflowStepKind) -> String {
        switch kind {
        case .prompt: return L("Prompt Step")
        case .ask: return L("Ask Step")
        }
    }

    private var stepsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Steps"))
                .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgTertiary)
                .padding(.horizontal, 4)
            ForEach($steps) { $step in
                let index = steps.firstIndex { $0.id == step.id } ?? 0
                if index > 0 {
                    AnymorphDivider()
                }
                stepEditor($step, index: index)
            }
            HStack(spacing: 6) {
                Button {
                    steps.append(EditableStep(kind: .prompt))
                } label: {
                    Label(L("Add Prompt Step"), systemImage: "plus")
                }
                .morphPill(.secondary)
                .disabled(steps.count >= 16)
                Button {
                    steps.append(EditableStep(kind: .ask))
                } label: {
                    Label(L("Add Ask Step"), systemImage: "plus")
                }
                .morphPill(.secondary)
                .disabled(steps.count >= 16)
                Spacer(minLength: 0)
            }
            .padding(.top, 4)
        }
    }

    private func stepEditor(_ step: Binding<EditableStep>, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("\(index + 1).")
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgTertiary, tabular: true)
                Text(Self.kindLabel(step.wrappedValue.kind))
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                Spacer(minLength: 8)
                if steps.count > 1 {
                    Button {
                        let id = step.wrappedValue.id
                        steps.removeAll { $0.id == id }
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(AnymorphColor.fgSecondary)
                            .frame(width: 26, height: 26)
                            .modifier(MorphComposerHoverPlate(cornerRadius: AnymorphRadius.md))
                    }
                    .buttonStyle(.morphPlain)
                    .accessibilityLabel(L("Delete Step"))
                }
            }
            AnymorphTextField(L("Step Name (optional)"), text: step.name)
            switch step.wrappedValue.kind {
            case .prompt:
                promptEditor(step.prompt)
            case .ask:
                AnymorphTextField(L("Question"), text: step.questionTitle)
                AnymorphTextField(L("Details (optional)"), text: step.questionDetail)
                AnymorphTextField(L("Choices (comma separated)"), text: step.choicesCSV)
                HStack(spacing: 12) {
                    Text(L("Require reason"))
                        .anymorphText(.callout, weight: .base, color: AnymorphColor.fgPrimary)
                    Spacer(minLength: 8)
                    Toggle(L("Require reason"), isOn: step.requireReason)
                        .labelsHidden()
                        .toggleStyle(AnymorphSwitchStyle())
                        .accessibilityLabel(L("Require reason"))
                }
                .padding(.horizontal, 4)
                .padding(.top, 2)
            }
        }
    }

    private func promptEditor(_ prompt: Binding<String>) -> some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: prompt)
                .font(AnymorphFonts.font(.callout, weight: .base))
                .foregroundStyle(AnymorphColor.fgPrimary)
                .scrollContentBackground(.hidden)
                .padding(8)
                .accessibilityLabel(L("Instructions"))
            if prompt.wrappedValue.isEmpty {
                Text(L("e.g., Review the pull request in the payload and summarize the risks"))
                    .anymorphText(.callout, weight: .base, color: AnymorphColor.fgQuaternary)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 110)
        .background(RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous).fill(AnymorphColor.bgGrouped))
    }

    // MARK: Save

    private func save() {
        guard canSave else { return }
        isSaving = true
        // Keep each saved step's model, effort and access, which this editor does not change.
        let original = Dictionary((draft.existing?.steps ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let converted = steps.map { step -> CodeWorkflowStep in
            let kept = original[step.id]
            let isPrompt = step.kind == .prompt
            return CodeWorkflowStep(
                id: step.id,
                name: step.name.trimmingCharacters(in: .whitespacesAndNewlines),
                kind: step.kind,
                prompt: isPrompt ? step.prompt.trimmingCharacters(in: .whitespacesAndNewlines) : "",
                model: kept?.model,
                accessMode: kept?.accessMode,
                reasoningEffort: kept?.reasoningEffort,
                questionTitle: isPrompt ? "" : step.questionTitle.trimmingCharacters(in: .whitespacesAndNewlines),
                questionDetail: isPrompt ? "" : step.questionDetail.trimmingCharacters(in: .whitespacesAndNewlines),
                choices: isPrompt ? [] : step.choices,
                requireReason: isPrompt ? false : step.requireReason
            )
        }
        let input = CodeWorkflowUpsertRequest(
            projectId: projectId,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            description: description.trimmingCharacters(in: .whitespacesAndNewlines),
            enabled: draft.existing?.enabled ?? true,
            triggerType: triggerType,
            steps: converted
        )
        Task {
            let saved = await state.saveCodeWorkflow(input, editing: draft.existing)
            isSaving = false
            if saved {
                dismiss()
            }
        }
    }
}

// MARK: - Workflow menu

/// A workflow's commands, for the … in its header and a right-click on its sidebar row: edit it (the header has its
/// own Edit button), turn it off or on, rotate a webhook's token, and remove it after `onRemove` asks.
struct CodeWorkflowMenuItems: View {
    @Bindable var state: MorphAppState
    let workflow: CodeWorkflowDefinition
    var showsEdit = false
    let onRemove: () -> Void

    var body: some View {
        if showsEdit {
            Button {
                state.editCodeWorkflow(workflow)
            } label: {
                Label(L("Edit…"), systemImage: "pencil")
            }
        }
        Button {
            Task { await state.toggleCodeWorkflowEnabled(workflow) }
        } label: {
            Label(workflow.enabled ? L("Turn Off") : L("Turn On"), systemImage: workflow.enabled ? "pause" : "play.circle")
        }
        if workflow.triggerType == .webhook {
            Button {
                Task { await state.rotateCodeWorkflowHook(workflow) }
            } label: {
                Label(L("Rotate Token"), systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(state.codeWorkflowsRotatingToken.contains(workflow.id))
        }
        Divider()
        Button(role: .destructive, action: onRemove) {
            Label(L("Remove"), systemImage: "trash")
        }
    }
}

extension View {
    /// Asks before a workflow and its webhook endpoint are removed.
    func codeWorkflowDeleteDialog(state: MorphAppState, item: Binding<CodeWorkflowDefinition?>) -> some View {
        morphDialog(item: item) { workflow in
            MorphDialogContent(
                title: L("Delete Workflow?"),
                message: L("“%@” and its webhook endpoint will be removed.", workflow.name),
                confirmTitle: L("Remove"),
                isDestructive: true
            ) { _ in
                await state.deleteCodeWorkflow(workflow)
            }
        }
    }
}
