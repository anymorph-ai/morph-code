import SwiftUI
import MorphCore

// ENG-7636: repo switcher for the git inspector and the Manage Repositories sheet.

/// Compact pill strip choosing which repository the git inspector reads: the primary workspace or a sibling repo.
struct MorphCodeRepoSwitcherBar: View {
    let state: MorphAppState
    let project: CodeProject
    let thread: CodeThread?

    private var repos: [CodeProjectRepo] { project.additionalRepos ?? [] }
    private var selectedId: String? { state.selectedCodeRepoId(for: project.id) }
    private var canSync: Bool {
        !repos.isEmpty && !(thread?.branch ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    pill(L("Primary"), repoId: nil)
                    ForEach(repos) { repo in
                        pill(repo.name, repoId: repo.id)
                    }
                }
            }
            if canSync, let threadId = thread?.id {
                Button {
                    Task { await state.syncCodeThreadWorktrees(threadId: threadId) }
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(AnymorphButtonStyle(size: .inline, appearance: .ghost, iconOnly: true))
                .help(L("Sync worktrees"))
                .accessibilityLabel(L("Sync worktrees"))
            }
            Button {
                state.multiRepoSheetProjectId = project.id
            } label: {
                Image(systemName: repos.isEmpty ? "plus" : "gearshape")
            }
            .buttonStyle(AnymorphButtonStyle(size: .inline, appearance: .ghost, iconOnly: true))
            .help(L("Manage Repositories…"))
            .accessibilityLabel(L("Manage Repositories…"))
        }
    }

    private func pill(_ title: String, repoId: String?) -> some View {
        let isSelected = selectedId == repoId
        return Button(title) {
            guard !isSelected else { return }
            Task { await state.selectCodeRepo(repoId, for: project.id, threadId: thread?.id) }
        }
        .morphPill(isSelected ? .primary : .plain, height: 24)
        .fixedSize()
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Lists the primary workspace and sibling repositories of a project and attaches or unlinks siblings.
struct MorphCodeManageReposSheet: View {
    let state: MorphAppState
    let project: CodeProject
    let onClose: () -> Void

    @State private var path = ""
    @State private var name = ""
    @State private var defaultBranch = ""
    @State private var isWorking = false
    #if os(macOS)
    @State private var showFolderPicker = false
    #endif

    private var repos: [CodeProjectRepo] {
        (state.codeProjects.first { $0.id == project.id } ?? project).additionalRepos ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(L("Manage Repositories"))
                    .anymorphText(.headline, weight: .strong, color: AnymorphColor.fgPrimary)
                Spacer()
                Button(L("Done"), action: onClose)
                    .buttonStyle(AnymorphButtonStyle(size: .md, appearance: .ghost))
                    .keyboardShortcut(.cancelAction)
            }

            VStack(alignment: .leading, spacing: 10) {
                repoRow(name: project.name, path: project.workspacePath, badge: L("Primary"), removable: nil)
                ForEach(repos) { repo in
                    repoRow(name: repo.name, path: repo.path, badge: repo.defaultBranch, removable: repo)
                }
            }

            Text(L("Removing a repository only unlinks the folder from this project. Files on disk are kept."))
                .anymorphText(.caption, color: AnymorphColor.fgTertiary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text(L("Attach a sibling repository"))
                    .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgSecondary)
                HStack(spacing: 6) {
                    AnymorphTextField(L("Repository path"), text: $path)
                        .autocorrectionDisabled()
                    #if os(macOS)
                    Button(L("Browse…")) { showFolderPicker = true }
                        .buttonStyle(AnymorphButtonStyle(size: .md, appearance: .light))
                    #endif
                }
                HStack(spacing: 6) {
                    AnymorphTextField(L("Display name (optional)"), text: $name)
                    AnymorphTextField(L("Default branch (optional)"), text: $defaultBranch)
                        .autocorrectionDisabled()
                }
                HStack {
                    Spacer()
                    Button(L("Add repository")) {
                        isWorking = true
                        Task {
                            let added = await state.addCodeProjectRepo(projectId: project.id, path: path, name: name, defaultBranch: defaultBranch)
                            isWorking = false
                            if added {
                                path = ""; name = ""; defaultBranch = ""
                            }
                        }
                    }
                    .buttonStyle(AnymorphButtonStyle(size: .md, appearance: .solid))
                    .disabled(isWorking || path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 480)
        .sheet(isPresented: $showFolderPicker) {
            MorphMacFolderPicker(state: state, onPick: { picked in
                path = picked
                showFolderPicker = false
            }, onCancel: { showFolderPicker = false })
        }
        #endif
    }

    private func repoRow(name: String, path: String, badge: String?, removable: CodeProjectRepo?) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "folder")
                .foregroundStyle(AnymorphColor.fgTertiary)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(name)
                        .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                        .lineLimit(1)
                    if let badge, !badge.isEmpty { AnymorphBadge(badge) }
                }
                Text(path)
                    .anymorphText(.caption, color: AnymorphColor.fgTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if let repo = removable {
                Button {
                    isWorking = true
                    Task {
                        await state.removeCodeProjectRepo(projectId: project.id, repoId: repo.id)
                        isWorking = false
                    }
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(AnymorphButtonStyle(size: .inline, appearance: .ghost, iconOnly: true))
                .disabled(isWorking)
                .help(L("Remove from project"))
                .accessibilityLabel(L("Remove %@ from project", repo.name))
            }
        }
    }
}
