import SwiftUI
import MorphCore

/// Exports a thread as a redacted Markdown handoff, or imports one into a new idle draft thread (ENG-7637).
/// Nothing here sends a message: the created thread only gets its composer prefilled for review.
struct MorphCodeHandoffSheet: View {
    enum Mode: String, CaseIterable, Identifiable, Hashable {
        case export, `import`
        var id: Self { self }
        var title: String {
            switch self {
            case .export: L("Export")
            case .import: L("Import")
            }
        }
    }

    @Bindable var state: MorphAppState
    let threadId: String

    @State private var mode: Mode = .export
    @State private var handoff: CodePortableHandoff?
    @State private var isLoading = false
    @State private var isCreating = false
    @State private var note = ""
    @State private var title = ""
    @State private var summary = ""
    @State private var importText = ""
    @State private var projectId = ""
    @State private var model = ""

    private var sourceThread: CodeThread? { state.codeThreads.first { $0.id == threadId } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(L("Hand off thread")).anymorphText(.headline, weight: .emphasis)
                Spacer()
                Button(L("Close")) { state.codeHandoffSheetThreadId = nil }
                    .buttonStyle(AnymorphButtonStyle(size: .md, appearance: .ghost))
            }
            AnymorphUnderlineTabs(
                items: Mode.allCases,
                selection: $mode,
                title: { $0.title }
            )

            targetFields

            if mode == .export { exportBody } else { importBody }

            Text(L("Detected secrets are redacted. Handoff links only prefill a draft and never send automatically."))
                .anymorphText(.caption, color: AnymorphColor.fgTertiary)
        }
        .padding(20)
        .tint(AnymorphColor.fgPrimary)
        .background(AnymorphColor.bgBase)
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 560)
        #endif
        .task {
            let preferredProjectId = sourceThread.flatMap { state.codeListedProjectIds[$0.projectId] ?? $0.projectId }
            if let preferredProjectId, state.codeFolderProjects.contains(where: { $0.id == preferredProjectId }) {
                projectId = preferredProjectId
            } else {
                projectId = state.codeFolderProjects.first?.id ?? ""
            }
            model = sourceThread?.model ?? state.selectedCodeModel
            await regenerate()
        }
    }

    private var targetFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(L("Project"), selection: $projectId) {
                ForEach(state.codeFolderProjects) { project in
                    Text(project.name).tag(project.id)
                }
            }
            .tint(AnymorphColor.fgPrimary)
            if mode == .export {
                AnymorphTextField(L("Model"), text: $model)
            }
            AnymorphTextField(L("Title (optional)"), text: $title)
        }
        .anymorphText(.callout)
    }

    @ViewBuilder
    private var exportBody: some View {
        HStack(spacing: 8) {
            AnymorphTextField(L("Note for the next thread (optional)"), text: $note)
            Button(L("Regenerate")) { Task { await regenerate() } }
                .buttonStyle(AnymorphButtonStyle(size: .md, appearance: .light))
                .disabled(isLoading)
        }
        HStack(spacing: 8) {
            Text(L("Summary")).anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgSecondary)
            if let count = handoff?.recentMessages.count, count > 0 {
                AnymorphBadge(L("%d messages", count))
            }
            if isLoading { ProgressView().controlSize(.small) }
        }
        markdownEditor($summary)
        HStack(spacing: 8) {
            Button(L("Copy Markdown")) {
                state.copyHandoffText(summary, notice: L("Copied handoff Markdown."))
            }
            .buttonStyle(AnymorphButtonStyle(size: .md, appearance: .light))
            .disabled(summary.isEmpty)
            Button(L("Copy morph:// Link")) {
                if let link = deepLink() {
                    state.copyHandoffText(link, notice: L("Copied handoff link."))
                }
            }
            .buttonStyle(AnymorphButtonStyle(size: .md, appearance: .light))
            .disabled(summary.isEmpty)
            Spacer()
            Button(L("Create Handoff Thread")) { create(summary, model: model) }
                .buttonStyle(AnymorphButtonStyle(size: .md, appearance: .solid))
                .disabled(summary.isEmpty || projectId.isEmpty || isCreating)
        }
    }

    @ViewBuilder
    private var importBody: some View {
        Text(L("Paste a Markdown handoff")).anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgSecondary)
        markdownEditor($importText)
        HStack {
            Spacer()
            Button(L("Create Draft Thread")) { create(importText, model: nil) }
                .buttonStyle(AnymorphButtonStyle(size: .md, appearance: .solid))
                .disabled(!importText.hasNonWhitespaceContent || projectId.isEmpty || isCreating)
        }
    }

    private func markdownEditor(_ text: Binding<String>) -> some View {
        TextEditor(text: text)
            .anymorphText(.footnote, monospaced: true)
            .scrollContentBackground(.hidden)
            .tint(AnymorphColor.fgPrimary)
            .padding(8)
            .frame(minHeight: 220)
            .background(AnymorphColor.bgSurface, in: RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous).strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
    }

    private func regenerate() async {
        isLoading = true
        defer { isLoading = false }
        if let result = await state.generateCodeThreadHandoff(threadId: threadId, note: note) {
            handoff = result
            summary = result.summaryMarkdown
            if title.isEmpty { title = result.sourceTitle }
        }
    }

    private func deepLink() -> String? {
        let project = state.codeProjects.first { $0.id == projectId }
        return MorphNewThreadDeepLink(
            project: project?.id,
            path: nil,
            title: title.isEmpty ? nil : title,
            model: model.isEmpty ? nil : model,
            effort: nil,
            envMode: nil,
            branch: nil,
            prompt: summary
        ).buildURL()?.absoluteString
    }

    private func create(_ markdown: String, model: String?) {
        isCreating = true
        Task {
            defer { isCreating = false }
            await state.createCodeThreadFromHandoff(
                projectId: projectId,
                title: title,
                model: (model?.isEmpty ?? true) ? nil : model,
                reasoningEffort: nil,
                executionTarget: nil,
                summaryMarkdown: markdown
            )
        }
    }
}
