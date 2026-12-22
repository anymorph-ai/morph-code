import SwiftUI
import MorphCore
import AppKit

/// Which changes the `변경사항` tab lists: the working tree, the branch against its base branch, or recent commits.
enum InspectorDiffScope: String, CaseIterable, Identifiable, Hashable {
    case workingTree
    case branch
    case commits

    var id: String { rawValue }
    var title: String {
        switch self {
        case .workingTree: return L("Working Tree")
        case .branch: return L("Branch Diff__v2")
        case .commits: return L("Commit History")
        }
    }
}

enum InspectorDiffLayout: String, CaseIterable, Identifiable, Hashable {
    case unified
    case split

    var id: String { rawValue }
    var title: String {
        switch self {
        case .unified: return L("Unified")
        case .split: return L("Side-by-Side")
        }
    }
}

enum InspectorFilesMode: String, CaseIterable, Identifiable, Hashable {
    case tree
    case artifacts

    var id: String { rawValue }
    var title: String {
        switch self {
        case .tree: return L("File Explorer")
        case .artifacts: return L("Artifacts")
        }
    }
}

struct InspectorPendingMerge: Identifiable {
    let id = UUID()
    let number: Int
    let method: String
    let head: String
    let base: String

    var methodLabel: String {
        switch method {
        case "merge": return L("Merge Commit")
        case "rebase": return L("Rebase")
        default: return L("Squash")
        }
    }
}

/// Right-hand inspector pane (macOS) / sheet (iPhone) for Morph Code. It holds tabs per thread, the way Codex's and
/// Antigravity's side panels do (`MorphCodeInspectorTabStrip`):
/// - Changes: working tree or branch diff and commit history, Fetch/Pull/Push/Stash, PR & CI status with failing
///   CI logs and review threads, syntax-highlighted unified or side-by-side diff with inline review comments,
///   stage/unstage/discard, AI commit message & amend, AI code review, worktrees.
/// - Files: workspace file tree explorer and project artifacts.
/// - Terminal (any number): an interactive ANSI PTY shell each, with search, links, split panes, send-to-agent,
///   clear, restart and saved scripts.
/// - Browser (any number): the project's dev server or any page in a built-in web view.
/// - Side Chat (any number, Mac) and files opened beside the thread.
private struct InspectorDeckContextKey: Equatable, Sendable {
    let projectId: String?
    let threadId: String?
    let showDeveloperInspector: Bool
    let isWide: Bool
}

public struct MorphCodeInspectorView: View {
    @Bindable var state: MorphAppState
    /// Room the window's traffic lights take at the top bar's leading edge, in full view with the sidebar hidden.
    var titlebarLeadingInset: CGFloat = 0
    @Environment(\.openURL) private var openURL
    @Environment(\.morphTabPaneVisibility) private var paneVisibility
    @AppStorage(MorphAppState.developerInspectorDefaultsKey) private var showDeveloperInspector = false
    @State private var lightboxImage: MorphLightboxImageItem?
    @State private var openedFile: MorphFileItem?
    /// Boolean threshold replacing continuous per-pixel `inspectorWidth` so dragging the divider never invalidates tabs.
    @State private var isCompactInspectorWidth = true

    public init(state: MorphAppState, titlebarLeadingInset: CGFloat = 0) {
        self.state = state
        self.titlebarLeadingInset = titlebarLeadingInset
    }

    private var isInspectorVisible: Bool {
        state.isCodeInspectorPresented && state.appMode == .code && (paneVisibility?.isVisible ?? true)
    }

    private var activeThread: CodeThread? { state.selectedCodeThread }
    /// The open thread's project, or on the new-thread screen the folder project picked there.
    private var activeProject: CodeProject? {
        let projectId = activeThread?.projectId ?? state.codeNewThreadDraft?.projectId
        return state.codeCatalogIndex.project(id: projectId)
    }
    private var isWide: Bool { !isCompactInspectorWidth }
    private var activeTab: CodeInspectorTab? { state.codeInspectorTabs.active }

    public var body: some View {
        let visible = isInspectorVisible
        let currentProject = activeProject
        let currentThread = activeThread
        let currentTabs = state.codeInspectorTabs
        let contextKey = InspectorDeckContextKey(
            projectId: currentProject?.id,
            threadId: currentThread?.id,
            showDeveloperInspector: showDeveloperInspector,
            isWide: isWide
        )

        VStack(spacing: 0) {
            MorphCodeInspectorTabStrip(
                state: state,
                showDeveloperInspector: $showDeveloperInspector,
                leadingInset: titlebarLeadingInset
            )

            if currentTabs.isEmpty {
                // No tab yet: the New Tab launcher, as Codex and Antigravity show an empty panel.
                MorphCodeInspectorLauncher(
                    state: state,
                    project: currentProject,
                    thread: currentThread,
                    onOpenArtifact: openArtifact
                )
            } else {
                MorphCodeInspectorTabDeck(
                    activeId: currentTabs.activeId,
                    isContainerVisible: visible,
                    contextKey: contextKey,
                    tabs: currentTabs.tabs
                ) { tab, isTabActive in
                    tabContent(
                        tab,
                        isActive: isTabActive,
                        project: currentProject,
                        thread: currentThread
                    )
                }
            }
        }
        .background(AnymorphColor.bgBase)
        .onChange(of: currentTabs.activeId) { _, _ in
            if activeTab?.kind == .terminal, !showDeveloperInspector {
                showDeveloperInspector = true
            }
            // The tab showing takes the keys from a field of the tab before.
            if let window = NSApp.keyWindow, window.firstResponder is NSText {
                window.makeFirstResponder(nil)
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 540 } action: { isCompact in
            if isCompactInspectorWidth != isCompact {
                isCompactInspectorWidth = isCompact
            }
        }
        .onChange(of: state.codeInspectorFileTreeRequest) { _, _ in
            // ⇧⌘E asks for the project's tree, which the developer view shows.
            showDeveloperInspector = true
        }
        .morphImagePreview($lightboxImage)
        .morphFilePreview($openedFile, load: fileLoader, openInPanel: filePanelOpener) { message in
            state.showError(message)
        }
        .sheet(isPresented: Binding(
            get: { state.multiRepoSheetProjectId != nil },
            set: { if !$0 { state.multiRepoSheetProjectId = nil } }
        )) {
            if let pid = state.multiRepoSheetProjectId,
               let project = state.codeCatalogIndex.project(id: pid) ?? state.codeProjects.first(where: { $0.id == pid }) {
                MorphCodeManageReposSheet(state: state, project: project) {
                    state.multiRepoSheetProjectId = nil
                }
            }
        }
        .task(id: "\(visible)|\(currentProject?.id ?? "")|\(currentThread?.id ?? "")|\(activeTab?.kind.rawValue ?? "")|\(state.localBridgeOnline)") {
            guard visible, let pid = currentProject?.id, let kind = activeTab?.kind else { return }
            let tid = currentThread?.id
            // Brief debounce so rapid thread switching cancels intermediate inspector git/PR/tree fetches.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, isInspectorVisible else { return }
            switch kind {
            case .changes:
                if state.selectedCodeRepoId(for: pid) == nil {
                    async let gitTask: Void = state.refreshCodeGitStatus(projectId: pid, threadId: tid)
                    async let prTask: Void = state.refreshCodeGitPR(projectId: pid, threadId: tid)
                    _ = await (gitTask, prTask)
                    if !Task.isCancelled, isInspectorVisible, state.selectedCodeRepoId(for: pid) == nil,
                       state.codeGitStatus(projectId: pid, threadId: tid)?.isRepo == true {
                        await Self.refreshOpenPRDetails(state: state, projectId: pid, threadId: tid)
                    }
                } else {
                    await state.refreshCodeGitStatus(projectId: pid, threadId: tid)
                }
            case .files:
                let rootKey = state.workspaceTreeKey(projectId: pid, threadId: tid, path: "")
                if state.codeWorkspaceTreeByKey[rootKey] == nil,
                   !state.codeWorkspaceTreeLoadingKeys.contains(rootKey) {
                    await state.loadCodeWorkspaceTree(projectId: pid, threadId: tid, path: "")
                }
            case .browser:
                if state.codeProjectScriptsByProject[pid] == nil {
                    await state.refreshCodeProjectScripts(projectId: pid)
                }
            case .terminal, .sideChat, .subagent, .file, .launcher:
                break
            }
        }
    }

    /// What a tab shows.
    @ViewBuilder
    private func tabContent(
        _ tab: CodeInspectorTab,
        isActive: Bool,
        project: CodeProject?,
        thread: CodeThread?
    ) -> some View {
        switch tab.kind {
        case .changes:
            MorphCodeInspectorChangesPane(
                state: state,
                activeProject: project,
                activeThread: thread,
                showDeveloperInspector: showDeveloperInspector,
                isWide: isWide,
                isActiveTab: isActive
            )
        case .files:
            MorphCodeInspectorFilesPane(
                state: state,
                activeProject: project,
                activeThread: thread,
                showDeveloperInspector: showDeveloperInspector,
                isActiveTab: isActive,
                lightboxImage: $lightboxImage,
                onOpenArtifact: openArtifact
            )
        case .terminal:
            MorphCodeInspectorTerminalPane(
                state: state,
                tab: tab,
                activeProject: project,
                activeThread: thread,
                isWide: isWide,
                isActiveTab: isActive
            )
        case .browser:
            MorphWebPreviewView(state: state, project: project, thread: thread, tab: tab)
        case .sideChat:
            MorphCodeSideChatPane(state: state, parent: thread, tab: tab)
        case .subagent:
            MorphCodeSubagentPane(state: state, parent: thread, tab: tab)
        case .file:
            MorphCodeFilePane(state: state, tab: tab)
        case .launcher:
            MorphCodeInspectorLauncher(
                state: state,
                project: project,
                thread: thread,
                onOpenArtifact: openArtifact
            )
        }
    }

    /// Loads a file of the open project, from this Mac or the server.
    private var fileLoader: (String) async -> Data? {
        let projectId = activeProject?.id
        let threadId = activeThread?.id
        let isLocal = projectId.map { state.isLocalCodeProject($0) } ?? false
        return { source in
            await state.loadCodeFileData(source: source, projectId: projectId, threadId: threadId, isLocal: isLocal, preferPreview: false)
        }
    }

    /// Keep artifacts in this inspector instead of stacking another sheet on top.
    private var filePanelOpener: ((MorphFileItem, @escaping (String) async -> Data?) -> Void)? {
        let state = state
        return { file, load in state.openCodeInspectorFile(file, load: load) }
    }

    func openArtifact(_ art: CodeArtifact) {
        let localURL: URL?
        if let pid = activeProject?.id, !art.filePath.isEmpty {
            localURL = state.resolveLocalCodeFileURL(
                source: art.filePath,
                projectId: pid,
                threadId: activeThread?.id,
                isLocal: state.isLocalCodeProject(pid)
            )
        } else {
            localURL = nil
        }
        openedFile = MorphFileItem(
            id: art.id,
            name: art.name,
            path: art.filePath,
            mimeType: art.mimeType,
            text: art.previewText,
            source: art.contentUrl ?? "/v1/code/artifacts/\(art.id)/content",
            localURL: localURL
        )
    }

    // MARK: - Shared Controls

    static func toolButton(_ title: String, icon: String, detail: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            toolLabel(title, icon: icon, detail: detail)
        }
        .buttonStyle(.morphPlain)
    }

    static func toolLabel(_ title: String, icon: String, detail: String? = nil, showsChevron: Bool = false) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .medium))
            Text(title)
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                .lineLimit(1)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true, monospaced: true)
                    .lineLimit(1)
            }
            if showsChevron {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgQuaternary)
            }
        }
        .foregroundStyle(AnymorphColor.fgSecondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                .fill(AnymorphColor.bgSubtle)
                .overlay(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous).strokeBorder(AnymorphColor.strokeLight, lineWidth: 1))
        )
        .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous))
    }

    static func branchChip(_ title: String, prefix: String? = nil) -> some View {
        HStack(spacing: 5) {
            MorphLucideIcon(.gitBranch, size: 11)
                .foregroundStyle(AnymorphColor.fgSecondary)
            if let prefix {
                Text(prefix)
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
            }
            Text(title)
                .anymorphText(.caption, weight: .strong, color: AnymorphColor.fgPrimary, monospaced: true)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(AnymorphColor.fgQuaternary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous).fill(AnymorphColor.bgGrouped))
    }

    static func sectionTitle(_ text: String) -> some View {
        Text(text)
            .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary, tabular: true)
    }

    /// Loads review threads and comments when the branch has an open PR.
    @MainActor
    static func refreshOpenPRDetails(state: MorphAppState, projectId: String, threadId: String?) async {
        guard let pr = state.codeGitPR(projectId: projectId, threadId: threadId)?.pr, pr.state.uppercased() == "OPEN" else { return }
        await state.refreshCodeGitPRDetails(projectId: projectId, threadId: threadId, number: pr.number)
    }

    static func groupedPanel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous).fill(AnymorphColor.bgGrouped))
    }
}

// MARK: - 1. Changes

/// Isolated Changes inspector tab owning its own commit, worktree, PR, diff, and review drafts so typing never
/// invalidates `MorphCodeInspectorView` or sibling mounted inspector tabs.
private struct MorphCodeInspectorChangesPane: View {
    @Bindable var state: MorphAppState
    let activeProject: CodeProject?
    let activeThread: CodeThread?
    let showDeveloperInspector: Bool
    let isWide: Bool
    let isActiveTab: Bool
    @Environment(\.openURL) private var openURL

    @State private var showDetailedDiffs = false
    @State private var diffScope: InspectorDiffScope = .workingTree
    @State private var diffLayout: InspectorDiffLayout = .unified
    @State private var branchDiffBase: String?
    @State private var branchHunks: [String: [InspectorDiffHunk]] = [:]
    @State private var branchDiffParseTask: Task<Void, Never>?
    @State private var expandedFileKeys: Set<String> = []
    @State private var commitMessage = ""
    @State private var isCommitting = false
    @State private var amendCommit = false
    @State private var isGeneratingCommitMessage = false

    // Worktrees
    @State private var showWorktreePanel = false
    @State private var worktreeBranchDraft = ""
    @State private var worktreeBaseBranch: String?
    @State private var worktreePendingRemoval: String?
    @State private var removeBranchToo = false

    // PR, Review Guide & Watch
    @State private var showPRForm = false
    @State private var prTitleDraft = ""
    @State private var prBodyDraft = ""
    @State private var prBaseDraft: String?
    @State private var prIsDraft = false
    @State private var showAllChecks = false
    @State private var pendingMerge: InspectorPendingMerge?
    @State private var expandedCheckLogs: Set<String> = []
    @State private var showReviewThreads = true
    @State private var resolvingReviewThreads: Set<String> = []
    @State private var prGuideByThread: [String: CodePRGuide] = [:]
    @State private var isLoadingPRGuide = false
    @State private var showPRGuideDetails = true
    @State private var prWatchOverrideByKey: [String: Bool] = [:]
    @State private var isUpdatingPRWatch = false

    // Commit history & AI review
    @State private var expandedCommits: Set<String> = []
    @State private var commitHunks: [String: [String: [InspectorDiffHunk]]] = [:]
    @State private var showReviewResult = true

    private var activeGit: CodeGitStatus? {
        guard let pid = activeProject?.id else { return nil }
        return state.codeGitStatus(projectId: pid, threadId: activeThread?.id)
    }

    private var activeWorkDir: String? {
        if let wt = activeThread?.worktreePath, !wt.isEmpty { return wt }
        return activeProject?.workspacePath
    }

    private var effectiveDiffLayout: InspectorDiffLayout { isWide ? diffLayout : .unified }

    private func toolButton(_ title: String, icon: String, detail: String? = nil, action: @escaping () -> Void) -> some View {
        MorphCodeInspectorView.toolButton(title, icon: icon, detail: detail, action: action)
    }

    private func toolLabel(_ title: String, icon: String, detail: String? = nil, showsChevron: Bool = false) -> some View {
        MorphCodeInspectorView.toolLabel(title, icon: icon, detail: detail, showsChevron: showsChevron)
    }

    private func branchChip(_ title: String, prefix: String? = nil) -> some View {
        MorphCodeInspectorView.branchChip(title, prefix: prefix)
    }

    private func sectionTitle(_ text: String) -> some View {
        MorphCodeInspectorView.sectionTitle(text)
    }

    private func groupedPanel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        MorphCodeInspectorView.groupedPanel(content)
    }

    private func refreshOpenPRDetails(projectId: String, threadId: String?) async {
        await MorphCodeInspectorView.refreshOpenPRDetails(state: state, projectId: projectId, threadId: threadId)
    }

    var body: some View {
        ScrollView {
            changesContent
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
        }
        .scrollIndicators(.never)
        .morphDialog(item: $pendingMerge) { merge in
            MorphDialogContent(
                title: L("Merge PR #%@?", merge.number),
                message: L("Merge %2$@ into %3$@ using %1$@ and delete the remote branch.", merge.methodLabel, merge.head, merge.base),
                confirmTitle: L("Merge__v2")
            ) { _ in
                guard let pid = activeProject?.id, state.selectedCodeRepoId(for: pid) == nil else { return }
                _ = await state.mergeCodeGitPR(projectId: pid, threadId: activeThread?.id, number: merge.number, method: merge.method, deleteBranch: true)
            }
        }
    }

    @ViewBuilder
    private var changesContent: some View {
        if let proj = activeProject {
            let git = activeGit
            let isSibling = state.selectedCodeRepoId(for: proj.id) != nil
            let activeBranchDiffText: String? = (isActiveTab && diffScope == .branch)
                ? (state.codeGitBranchDiffs[.init(projectId: proj.id, threadId: activeThread?.id, base: branchDiffBase)]?.diff ?? "")
                : nil
            VStack(alignment: .leading, spacing: 14) {
                branchBar(proj: proj, git: git)
                if isSibling || !(proj.additionalRepos ?? []).isEmpty {
                    MorphCodeRepoSwitcherBar(state: state, project: proj, thread: activeThread)
                }

                if !isSibling, state.isLocalCodeProject(proj.id), let dir = activeWorkDir {
                    quickOpenBar(dir: dir)
                }

                if let git, git.isRepo {
                    if isSibling {
                        Text(L("Attached repository changes are read-only."))
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
                        workingTreeChanges(projectId: proj.id, git: git)
                    } else if showDeveloperInspector {
                        remoteToolbar(projectId: proj.id, git: git)
                        if showWorktreePanel {
                            worktreePanel(projectId: proj.id, git: git)
                        }
                        prSection(projectId: proj.id, git: git)
                        scopeBar(projectId: proj.id)
                        reviewResultSection(projectId: proj.id)
                        switch diffScope {
                        case .workingTree:
                            workingTreeChanges(projectId: proj.id, git: git)
                        case .branch:
                            branchChanges(projectId: proj.id)
                        case .commits:
                            commitHistory(projectId: proj.id)
                        }
                    } else {
                        if showWorktreePanel {
                            worktreePanel(projectId: proj.id, git: git)
                        }
                        prSection(projectId: proj.id, git: git)
                        detailedDiffDisclosure(projectId: proj.id, git: git)
                    }
                    if !isSibling, let thread = activeThread {
                        MorphCodeSnapshotsView(state: state, threadId: thread.id)
                    }
                } else if state.isLoadingCodeGit && git == nil {
                    HStack(spacing: 8) {
                        MorphAntigravityDots(dotSize: 2.2, spacing: 2.0)
                        Text(L("Checking Git status…"))
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                    }
                } else if git != nil {
                    Text(L("This folder is not a Git repository."))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                }
            }
            #if DEBUG
            .onChange(of: MorphInspectorQA.shared.showsWorktreePanel, initial: true) { _, shows in
                if shows { showWorktreePanel = true }
            }
            #endif
            .task(id: "\(isActiveTab)|\(proj.id)|\(activeThread?.id ?? "")|\(isSibling)|\(git?.isRepo == true)|\(diffScope.rawValue)|\(branchDiffBase ?? "")") {
                guard isActiveTab, !isSibling, activeGit?.isRepo == true else { return }
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled, isActiveTab, state.selectedCodeRepoId(for: proj.id) == nil else { return }
                switch diffScope {
                case .workingTree:
                    break
                case .branch:
                    await state.refreshCodeGitBranchDiff(projectId: proj.id, threadId: activeThread?.id, base: branchDiffBase)
                case .commits:
                    await state.refreshCodeGitLog(projectId: proj.id, threadId: activeThread?.id)
                }
            }
            .onChange(of: activeBranchDiffText, initial: true) { _, diff in
                branchDiffParseTask?.cancel()
                guard let diff else { return }
                if diff.isEmpty {
                    branchHunks = [:]
                    return
                }
                let cacheScope = "branch|\(proj.id)|\(activeThread?.id ?? "")|\(branchDiffBase ?? "")"
                if let cached = InspectorParsedDiffCache.shared.get(scope: cacheScope, diff: diff) {
                    branchHunks = cached
                    return
                }
                branchDiffParseTask = Task {
                    let parsed = await Task.detached(priority: .userInitiated) {
                        InspectorDiffParser.parseFiles(diff: diff)
                    }.value
                    guard !Task.isCancelled else { return }
                    InspectorParsedDiffCache.shared.set(parsed, scope: cacheScope, diff: diff)
                    branchHunks = parsed
                }
            }
        } else {
            Text(L("Select a project to view changes."))
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
        }
    }

    @ViewBuilder
    private func detailedDiffDisclosure(projectId: String, git: CodeGitStatus) -> some View {
        let changedCount = git.files.count
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(AnymorphMotion.fast) { showDetailedDiffs.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: showDetailedDiffs ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(AnymorphColor.fgQuaternary)
                        .frame(width: 10)
                    Text(L("View Changed Files"))
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                    if changedCount > 0 {
                        AnymorphBadge("\(changedCount)")
                    }
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                        .fill(AnymorphColor.bgSubtle)
                        .overlay(
                            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                                .strokeBorder(AnymorphColor.strokeLight, lineWidth: 1)
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
            }
            .buttonStyle(.morphPlain)

            if showDetailedDiffs {
                remoteToolbar(projectId: projectId, git: git)
                scopeBar(projectId: projectId)
                reviewResultSection(projectId: projectId)
                switch diffScope {
                case .workingTree:
                    workingTreeChanges(projectId: projectId, git: git)
                case .branch:
                    branchChanges(projectId: projectId)
                case .commits:
                    commitHistory(projectId: projectId)
                }
            }
        }
    }

    private func branchBar(proj: CodeProject, git: CodeGitStatus?) -> some View {
        let isSibling = state.selectedCodeRepoId(for: proj.id) != nil
        let tid = activeThread?.id
        return HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if isSibling, let git, git.isRepo {
                        branchChip(git.branch.isEmpty ? "HEAD" : git.branch)
                    } else if let git, git.isRepo {
                        Menu {
                            InspectorBranchMenuItems(title: L("Branch"), branches: git.branches, selected: git.branch) { br in
                                Task { await state.checkoutCodeBranch(projectId: proj.id, threadId: tid, branch: br) }
                            }
                        } label: {
                            branchChip(git.branch.isEmpty ? "HEAD" : git.branch)
                        }
                        .morphNativeMenuButton(name: "code-branch")
                        .fixedSize()
                        .accessibilityLabel(L("Branch %@", git.branch.isEmpty ? "HEAD" : git.branch))
                    } else {
                        Text(proj.name)
                            .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgSecondary)
                            .lineLimit(1)
                    }

                    if !isSibling, git?.isRepo == true {
                        Button(showWorktreePanel ? L("Close Worktree__v2") : L("Worktree__v2")) {
                            withAnimation(AnymorphMotion.fast) { showWorktreePanel.toggle() }
                        }
                        .morphPill(.plain)
                        .fixedSize()
                    }
                    if !isSibling, (proj.additionalRepos ?? []).isEmpty {
                        Button {
                            state.multiRepoSheetProjectId = proj.id
                        } label: {
                            Image(systemName: "plus.rectangle.on.folder")
                        }
                        .buttonStyle(AnymorphButtonStyle(size: .inline, appearance: .ghost, iconOnly: true))
                        .help(L("Manage Repositories…"))
                        .accessibilityLabel(L("Manage Repositories…"))
                    }
                }
            }

            Button {
                Task {
                    if !isSibling, state.selectedCodeRepoId(for: proj.id) == nil {
                        async let gitTask: Void = state.refreshCodeGitStatus(projectId: proj.id, threadId: tid)
                        async let prTask: Void = state.refreshCodeGitPR(projectId: proj.id, threadId: tid)
                        _ = await (gitTask, prTask)
                        guard !isSibling, state.selectedCodeRepoId(for: proj.id) == nil else { return }
                        await refreshOpenPRDetails(projectId: proj.id, threadId: tid)
                        guard activeThread?.id == tid, activeProject?.id == proj.id else { return }
                        switch diffScope {
                        case .workingTree:
                            break
                        case .branch:
                            await state.refreshCodeGitBranchDiff(projectId: proj.id, threadId: activeThread?.id, base: branchDiffBase)
                        case .commits:
                            await state.refreshCodeGitLog(projectId: proj.id, threadId: activeThread?.id)
                        }
                    } else {
                        await state.refreshCodeGitStatus(projectId: proj.id, threadId: tid)
                    }
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgSecondary)
            }
            .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
            .help(L("Refresh Git status"))
        }
    }

    private func quickOpenBar(dir: String) -> some View {
        HStack(spacing: 6) {
            toolButton("Finder", icon: "folder") {
                NSWorkspace.shared.open(URL(fileURLWithPath: dir))
            }
            toolButton("IDE", icon: "chevron.left.forwardslash.chevron.right") {
                openInPreferredIDE(dir: dir)
            }
            toolButton(L("External Terminal"), icon: "terminal") {
                openInExternalTerminal(dir: dir)
            }
        }
    }

    private func openInPreferredIDE(dir: String) {
        let dirURL = URL(fileURLWithPath: dir)
        let bundleIDs = ["com.todesktop.230313mzl4w4u92", "com.microsoft.VSCode", "com.google.antigravity", "dev.zed.Zed"]
        for bid in bundleIDs {
            if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
                NSWorkspace.shared.open([dirURL], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
                return
            }
        }
        NSWorkspace.shared.open(dirURL)
    }

    private func openInExternalTerminal(dir: String) {
        let dirURL = URL(fileURLWithPath: dir)
        let bundleIDs = ["com.mitchellh.ghostty", "com.googlecode.iterm2", "com.apple.Terminal"]
        for bid in bundleIDs {
            if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
                NSWorkspace.shared.open([dirURL], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
                return
            }
        }
    }

    // MARK: Remote toolbar

    private func remoteToolbar(projectId: String, git: CodeGitStatus) -> some View {
        let tid = activeThread?.id
        let ahead = git.ahead ?? 0
        let behind = git.behind ?? 0
        let stashCount = git.stashCount ?? 0
        let hasRemote = git.hasRemote != false
        let busy = state.isBusyCodeGitOp
        var pushDetail: String?
        if ahead > 0 || behind > 0 { pushDetail = "↑\(ahead) ↓\(behind)" }

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                toolButton("Fetch", icon: "arrow.triangle.2.circlepath") {
                    Task { await state.gitFetchCode(projectId: projectId, threadId: tid) }
                }
                .fixedSize()
                .disabled(busy || !hasRemote)
                .help(L("Refresh remote branch info"))

                toolButton("Pull", icon: "arrow.down", detail: behind > 0 ? "\(behind)" : nil) {
                    Task { await state.gitPullCode(projectId: projectId, threadId: tid) }
                }
                .fixedSize()
                .disabled(busy || !hasRemote)
                .help(L("Pull remote changes"))

                toolButton("Push", icon: "arrow.up", detail: pushDetail) {
                    Task { await state.gitPushCode(projectId: projectId, threadId: tid) }
                }
                .fixedSize()
                .disabled(busy || !hasRemote)
                .help(hasRemote ? L("Push to remote (%1$@ ahead · %2$@ behind)", ahead, behind) : L("No remote repository"))

                if busy {
                    MorphAntigravityDots(dotSize: 2.0, spacing: 2.0)
                }

                Menu {
                    Button {
                        Task { await state.gitStashCode(projectId: projectId, threadId: tid, action: "push") }
                    } label: {
                        Label(L("Stash Changes"), systemImage: "tray.and.arrow.down")
                        Text(L("Include untracked files"))
                    }
                    .disabled(git.files.isEmpty)
                    Button {
                        Task { await state.gitStashCode(projectId: projectId, threadId: tid, action: "pop") }
                    } label: {
                        Label(L("Restore"), systemImage: "tray.and.arrow.up")
                        Text(L("Pop latest stash"))
                    }
                    .disabled(stashCount == 0)
                    if let stashes = state.codeGitStashesByProject[projectId], !stashes.isEmpty {
                        Section(L("Recent Stashes")) {
                            ForEach(stashes.prefix(5)) { entry in
                                Text("\(entry.ref) · \(entry.message)")
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        toolLabel("Stash", icon: "tray", showsChevron: true)
                        if stashCount > 0 {
                            MorphCountBadge(stashCount)
                        }
                    }
                }
                .morphNativeMenuButton(name: "code-stash")
                .fixedSize()
                .disabled(busy)
            }
        }
    }

    // MARK: Worktrees

    private func worktreePanel(projectId: String, git: CodeGitStatus) -> some View {
        let mainPath = activeProject?.workspacePath
        let base = worktreeBaseBranch ?? git.baseBranch ?? git.branch
        return groupedPanel {
            sectionTitle("Worktree (\(git.worktrees.count))")
            ForEach(git.worktrees) { wt in
                worktreeRow(projectId: projectId, worktree: wt, isMain: wt.isMain ?? (wt.path == mainPath), mainBranch: git.baseBranch)
            }

            AnymorphDivider().padding(.vertical, 2)

            HStack(spacing: 6) {
                Text(L("New Worktree Branch"))
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                Spacer(minLength: 4)
                Menu {
                    InspectorBranchMenuItems(title: L("Base Branch"), branches: git.branches, selected: base) { br in
                        worktreeBaseBranch = br
                    }
                } label: {
                    branchChip(base.isEmpty ? "HEAD" : base, prefix: L("Base"))
                }
                .morphNativeMenuButton(name: "code-worktree-base")
                .fixedSize()
            }
            HStack(spacing: 6) {
                AnymorphTextField("feat/branch-name", text: $worktreeBranchDraft, appearance: .outlined) {
                    createWorktree(projectId: projectId, base: base)
                }
                Button(L("Create")) { createWorktree(projectId: projectId, base: base) }
                    .morphPill(.primary)
                    .disabled(worktreeBranchDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            AnymorphDivider().padding(.vertical, 2)

            Toggle(L("Auto-clean worktree on settle"), isOn: Binding(
                get: { state.codeProjectConfigByProject[projectId]?.autoCleanupWorktreeOnSettle ?? true },
                set: { enabled in Task { await state.updateCodeProjectAutoCleanupWorktree(projectId: projectId, enabled: enabled) } }
            ))
            .toggleStyle(AnymorphSwitchStyle())
            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
            HStack(spacing: 6) {
                Spacer(minLength: 4)
                Button(L("Clean settled worktrees")) {
                    Task { await state.cleanupCodeProjectWorktrees(projectId: projectId) }
                }
                .morphPill(.secondary)
                .disabled(state.isCleaningCodeWorktrees)
            }
        }
    }

    private func worktreeRow(projectId: String, worktree: CodeGitWorktree, isMain: Bool, mainBranch: String?) -> some View {
        let isCurrent = worktree.path == activeWorkDir
        let isPendingRemoval = worktreePendingRemoval == worktree.path
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                MorphLucideIcon(.gitBranch, size: 11)
                    .foregroundStyle(AnymorphColor.fgTertiary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(worktree.branch.isEmpty ? String(worktree.head.prefix(7)) : worktree.branch)
                        .anymorphText(.caption, weight: .strong, color: AnymorphColor.fgPrimary, monospaced: true)
                        .lineLimit(1)
                    Text(URL(fileURLWithPath: worktree.path).lastPathComponent)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if isMain { AnymorphBadge(L("Main")) }
                if isCurrent { AnymorphBadge(L("Current")) }
                if !isMain {
                    Menu {
                        Section(L("Apply to Main")) {
                            Button {
                                applyWorktree(projectId: projectId, path: worktree.path, target: mainBranch, mode: "merge")
                            } label: {
                                Text(L("Merge"))
                                Text(L("Apply with a merge commit"))
                            }
                            Button {
                                applyWorktree(projectId: projectId, path: worktree.path, target: mainBranch, mode: "squash")
                            } label: {
                                Text(L("Squash"))
                                Text(L("Combine into a single commit"))
                            }
                            Button {
                                applyWorktree(projectId: projectId, path: worktree.path, target: mainBranch, mode: "patch")
                            } label: {
                                Text(L("Patch"))
                                Text(L("Apply changes without committing"))
                            }
                        }
                    } label: {
                        toolLabel(L("Apply to Main"), icon: "arrow.triangle.merge", showsChevron: true)
                    }
                    .morphNativeMenuButton(name: "code-worktree-apply")
                    .fixedSize()
                    .disabled(state.isBusyCodeGitOp)

                    Button {
                        withAnimation(AnymorphMotion.fast) {
                            removeBranchToo = false
                            worktreePendingRemoval = isPendingRemoval ? nil : worktree.path
                        }
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(AnymorphColor.fgSecondary)
                    }
                    .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                    .help(L("Delete Worktree"))
                }
            }
            if isPendingRemoval {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("Delete this Worktree? Uncommitted changes will be lost."))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
                    HStack(spacing: 8) {
                        InspectorCheckbox(title: L("Also delete branch"), isOn: $removeBranchToo)
                        Spacer(minLength: 4)
                        Button(L("Cancel")) { worktreePendingRemoval = nil }
                            .morphPill(.plain, height: 24)
                        Button(L("Remove")) {
                            let deleteBranch = removeBranchToo
                            worktreePendingRemoval = nil
                            Task {
                                _ = await state.removeCodeWorktree(
                                    projectId: projectId,
                                    worktreePath: worktree.path,
                                    branch: worktree.branch.isEmpty ? nil : worktree.branch,
                                    deleteBranch: deleteBranch
                                )
                            }
                        }
                        .morphPill(.primary, height: 24)
                        .disabled(state.isBusyCodeGitOp)
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous).fill(AnymorphColor.bgSubtle))
            }
        }
        .padding(.vertical, 2)
    }

    private func createWorktree(projectId: String, base: String) {
        let br = worktreeBranchDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !br.isEmpty else { return }
        worktreeBranchDraft = ""
        showWorktreePanel = false
        let baseBranch = base.isEmpty ? nil : base
        Task { await state.createCodeWorktreeThread(projectId: projectId, branch: br, baseBranch: baseBranch) }
    }

    private func applyWorktree(projectId: String, path: String, target: String?, mode: String) {
        Task {
            _ = await state.applyCodeWorktree(projectId: projectId, threadId: activeThread?.id, worktreePath: path, targetBranch: target, mode: mode)
        }
    }

    // MARK: PR & CI

    @ViewBuilder
    private func prSection(projectId: String, git: CodeGitStatus) -> some View {
        if let status = state.codeGitPR(projectId: projectId, threadId: activeThread?.id) {
            if let pr = status.pr {
                prCard(projectId: projectId, pr: pr)
            } else if status.available {
                let base = git.baseBranch ?? "main"
                if !git.branch.isEmpty, git.branch != base, git.hasRemote != false {
                    createPRSection(projectId: projectId, git: git)
                }
            } else if let error = status.error, !error.isEmpty {
                Text(L("Unable to check PR status. %@", error))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    .lineLimit(2)
            }
        }
    }

    private func prCard(projectId: String, pr: CodeGitPullRequest) -> some View {
        let checks = pr.checks ?? []
        let summary = InspectorCheckSummary(checks: checks)
        let prState = pr.state.uppercased()
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("#\(pr.number)")
                    .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgTertiary, tabular: true, monospaced: true)
                Text(pr.title)
                    .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                if pr.isDraft == true { AnymorphBadge(L("Draft")) }
                AnymorphBadge(Self.prStateLabel(prState))
            }
            HStack(spacing: 6) {
                MorphLucideIcon(.gitBranch, size: 11)
                    .foregroundStyle(AnymorphColor.fgTertiary)
                Text("\(pr.headBranch) → \(pr.baseBranch)")
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary, monospaced: true)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let review = Self.reviewLabel(pr.reviewStatus) { AnymorphBadge(review) }
                if pr.mergeable?.uppercased() == "CONFLICTING" { AnymorphBadge(L("Conflicts")) }
            }
            if !checks.isEmpty {
                Button {
                    withAnimation(AnymorphMotion.fast) { showAllChecks.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        InspectorCheckMark(outcome: summary.overall)
                        Text(summary.label)
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Image(systemName: showAllChecks ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(AnymorphColor.fgQuaternary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .accessibilityLabel(L("CI checks %@", summary.label))

                // Failed checks stay listed so their logs are one click away; the chevron shows the rest.
                let visibleChecks = showAllChecks ? checks : checks.filter { InspectorCheckSummary.outcome($0) == .failed }
                if !visibleChecks.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(visibleChecks) { check in
                            checkRow(projectId: projectId, pr: pr, check: check)
                        }
                    }
                    .padding(.leading, 2)
                }
            }
            reviewThreadsSection(projectId: projectId, pr: pr)
            prReviewGuideSection(projectId: projectId, pr: pr)
            HStack(spacing: 6) {
                if let url = URL(string: pr.url) {
                    Button(L("Open on GitHub")) { openURL(url) }
                        .morphPill(.secondary, height: 26)
                }
                if prState == "OPEN", let thread = activeThread {
                    let watchKey = "\(thread.id)#\(pr.number)"
                    let isWatched = prWatchOverrideByKey[watchKey]
                        ?? (thread.linkedPRs?.first(where: { $0.number == pr.number })?.watched == true)
                    Button {
                        togglePRWatch(thread: thread, pr: pr, currentlyWatched: isWatched)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isWatched ? "bell.fill" : "bell")
                                .font(.system(size: 10, weight: .medium))
                            Text(isWatched ? L("Watching") : L("Auto-Watch"))
                        }
                    }
                    .morphPill(isWatched ? .secondary : .plain, height: 26)
                    .disabled(isUpdatingPRWatch)
                    .help(isWatched ? L("Stop auto-watching PR status") : L("Auto-watch PR until checks finish or it merges"))
                }
                Spacer(minLength: 4)
                if prState == "OPEN" {
                    Menu {
                        Section(L("Merge Method")) {
                            Button {
                                pendingMerge = InspectorPendingMerge(number: pr.number, method: "squash", head: pr.headBranch, base: pr.baseBranch)
                            } label: {
                                Text(L("Squash and Merge"))
                                Text(L("Combine commits into one"))
                            }
                            Button {
                                pendingMerge = InspectorPendingMerge(number: pr.number, method: "merge", head: pr.headBranch, base: pr.baseBranch)
                            } label: {
                                Text(L("Merge Commit"))
                                Text(L("Create a merge commit"))
                            }
                            Button {
                                pendingMerge = InspectorPendingMerge(number: pr.number, method: "rebase", head: pr.headBranch, base: pr.baseBranch)
                            } label: {
                                Text(L("Rebase and Merge"))
                                Text(L("Rebase commits onto base"))
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(L("Merge PR"))
                                .anymorphText(.caption, weight: .strong, color: AnymorphColor.fgInverse)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(AnymorphColor.fgInverse)
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 26)
                        .background(Capsule().fill(AnymorphColor.bgInverse))
                    }
                    .morphNativeMenuButton(name: "code-pr-merge")
                    .fixedSize()
                    .disabled(state.isBusyCodeGitOp || pr.isDraft == true)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                .fill(AnymorphColor.bgCard)
                .overlay(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous).strokeBorder(AnymorphColor.strokeLight, lineWidth: 1))
        )
    }

    @ViewBuilder
    private func prReviewGuideSection(projectId: String, pr: CodeGitPullRequest) -> some View {
        if let thread = activeThread {
            let guide = prGuideByThread[thread.id]
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                    Text(L("Review Guide"))
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                    Spacer(minLength: 4)
                    if isLoadingPRGuide {
                        MorphAntigravityDots(dotSize: 1.8, spacing: 1.8)
                    } else if guide != nil {
                        Button(showPRGuideDetails ? L("Collapse") : L("Expand")) {
                            withAnimation(AnymorphMotion.fast) { showPRGuideDetails.toggle() }
                        }
                        .buttonStyle(.morphPlain)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)

                        Button(L("Regenerate")) {
                            loadPRGuide(thread: thread, generate: true)
                        }
                        .buttonStyle(.morphPlain)
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                    } else {
                        Button(L("Generate / View Review Guide")) {
                            loadPRGuide(thread: thread, generate: true)
                        }
                        .morphPill(.secondary, height: 24)
                    }
                }

                if let guide, showPRGuideDetails {
                    VStack(alignment: .leading, spacing: 6) {
                        if !guide.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text(guide.summary)
                                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let why = guide.why?.trimmingCharacters(in: .whitespacesAndNewlines), !why.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("Background"))
                                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                                Text(why)
                                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if !guide.highlights.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(L("Key Changed Files"))
                                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                                ForEach(Array(guide.highlights.enumerated()), id: \.offset) { _, point in
                                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                                        Text("•")
                                            .anymorphText(.caption, color: AnymorphColor.fgQuaternary)
                                        Text(point)
                                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                        }
                        let risks = guide.risks ?? []
                        if !risks.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(L("What to Check"))
                                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                                ForEach(Array(risks.enumerated()), id: \.offset) { _, risk in
                                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                                        Text("•")
                                            .anymorphText(.caption, color: AnymorphColor.fgQuaternary)
                                        Text(risk)
                                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                        }
                        if let verification = guide.verification?.trimmingCharacters(in: .whitespacesAndNewlines), !verification.isEmpty {
                            Text(L("Verification: %@", verification))
                                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                            .fill(AnymorphColor.bgSubtle)
                    )
                }
            }
            .padding(.top, 2)
        }
    }

    private func loadPRGuide(thread: CodeThread, generate: Bool) {
        guard !isLoadingPRGuide else { return }
        isLoadingPRGuide = true
        let tid = thread.id
        let isLocal = state.isLocalCodeThread(tid)
        Task {
            defer { isLoadingPRGuide = false }
            do {
                let transport = try await state.codeTransport(local: isLocal)
                let guide = try await transport.fetchCodePRGuide(threadId: tid, generate: generate)
                prGuideByThread[tid] = guide
                showPRGuideDetails = true
            } catch {
                state.showError(L("Failed to load review guide. %@", error.localizedDescription))
            }
        }
    }

    private func togglePRWatch(thread: CodeThread, pr: CodeGitPullRequest, currentlyWatched: Bool) {
        guard !isUpdatingPRWatch else { return }
        isUpdatingPRWatch = true
        let tid = thread.id
        let watchKey = "\(tid)#\(pr.number)"
        let isLocal = state.isLocalCodeThread(tid)
        let repo = activeProject?.gitHubRepo
        Task {
            defer { isUpdatingPRWatch = false }
            do {
                let transport = try await state.codeTransport(local: isLocal)
                if currentlyWatched {
                    _ = try await transport.unwatchCodePR(threadId: tid, url: pr.url, number: pr.number)
                    prWatchOverrideByKey[watchKey] = false
                    state.showInfo(L("Stopped auto-watching PR #%@.", pr.number))
                } else {
                    _ = try await transport.watchCodePR(threadId: tid, url: pr.url, repo: repo, number: pr.number, until: "merged")
                    prWatchOverrideByKey[watchKey] = true
                    state.showInfo(L("Started auto-watching PR #%@.", pr.number))
                }
            } catch {
                state.showError(L("Failed to update PR auto-watch setting. %@", error.localizedDescription))
            }
        }
    }

    @ViewBuilder
    private func createPRSection(projectId: String, git: CodeGitStatus) -> some View {
        let base = prBaseDraft ?? git.baseBranch ?? "main"
        if showPRForm {
            groupedPanel {
                HStack {
                    sectionTitle(L("Create Pull Request"))
                    Spacer(minLength: 4)
                    Button {
                        withAnimation(AnymorphMotion.fast) { showPRForm = false }
                    } label: {
                        MorphLucideIcon(.x, size: 11)
                    }
                    .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                }
                AnymorphTextField(L("PR title"), text: $prTitleDraft, appearance: .outlined)
                AnymorphTextField(L("Description (optional)"), text: $prBodyDraft, appearance: .outlined)
                HStack(spacing: 8) {
                    Menu {
                        InspectorBranchMenuItems(
                            title: L("Base Branch__v2"),
                            branches: git.branches.filter { $0 != git.branch },
                            selected: base
                        ) { br in
                            prBaseDraft = br
                        }
                    } label: {
                        branchChip(base, prefix: "base")
                    }
                    .morphNativeMenuButton(name: "code-pr-base")
                    .fixedSize()
                    InspectorCheckbox(title: L("Draft"), isOn: $prIsDraft)
                    Spacer(minLength: 4)
                    Button(state.isBusyCodeGitOp ? L("Creating…") : L("Create PR")) {
                        submitPR(projectId: projectId, base: base)
                    }
                    .morphPill(.primary, height: 26)
                    .disabled(state.isBusyCodeGitOp || prTitleDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if (git.ahead ?? 0) > 0 {
                    Text(L("Unpushed commits (%@) will be pushed before creating the PR.", git.ahead ?? 0))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                }
            }
        } else {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.pull")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                Text(L("No open PR for %1$@ → %2$@.", git.branch, base))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(L("Create PR")) {
                    if prTitleDraft.isEmpty { prTitleDraft = Self.titleFromBranch(git.branch) }
                    withAnimation(AnymorphMotion.fast) { showPRForm = true }
                }
                .morphPill(.secondary, height: 26)
            }
        }
    }

    private func submitPR(projectId: String, base: String) {
        let title = prTitleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        let body = prBodyDraft
        let draft = prIsDraft
        Task {
            let ok = await state.createCodeGitPR(projectId: projectId, threadId: activeThread?.id, title: title, body: body, base: base, draft: draft)
            if ok {
                prTitleDraft = ""
                prBodyDraft = ""
                prIsDraft = false
                showPRForm = false
            }
        }
    }

    static func prStateLabel(_ state: String) -> String {
        switch state {
        case "OPEN": return L("Open__v2")
        case "MERGED": return L("Merged")
        case "CLOSED": return L("Closed")
        default: return state.capitalized
        }
    }

    static func reviewLabel(_ status: String?) -> String? {
        switch status?.uppercased() {
        case "APPROVED": return L("Approved")
        case "CHANGES_REQUESTED": return L("Changes Requested")
        case "REVIEW_REQUIRED": return L("Review Required")
        case .some(let raw) where !raw.isEmpty: return raw.capitalized
        default: return nil
        }
    }

    static func titleFromBranch(_ branch: String) -> String {
        let last = branch.split(separator: "/").last.map(String.init) ?? branch
        let words = last.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        guard let first = words.first else { return branch }
        return first.uppercased() + words.dropFirst()
    }

    // MARK: CI check logs

    private func checkRow(projectId: String, pr: CodeGitPullRequest, check: CodeGitCheckRun) -> some View {
        let scope = CodeGitHistoryScope(projectId: projectId, threadId: activeThread?.id)
        let key = "\(projectId)|\(scope.threadId ?? "")|\(pr.number)|\(check.name)"
        let expanded = expandedCheckLogs.contains(key)
        let failed = InspectorCheckSummary.outcome(check) == .failed
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    if expanded { expandedCheckLogs.remove(key) } else { expandedCheckLogs.insert(key) }
                } label: {
                    HStack(spacing: 6) {
                        InspectorCheckMark(outcome: InspectorCheckSummary.outcome(check))
                        Text(check.name)
                            .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(InspectorCheckSummary.label(for: check))
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        Image(systemName: expanded ? "chevron.up" : "text.alignleft")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(AnymorphColor.fgQuaternary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .help(expanded ? L("Collapse log") : L("View CI log"))

                if failed {
                    Button(L("Fix Failed CI")) {
                        instructCIFix(projectId: projectId, pr: pr, check: check)
                    }
                    .anymorphButton(size: .inline, appearance: .light)
                    .help(L("Insert failed check name and log tail into composer"))
                }
                if let link = check.url, let url = URL(string: link) {
                    Button {
                        openURL(url)
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(AnymorphColor.fgSecondary)
                    }
                    .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                    .help(L("Open check on GitHub"))
                }
            }
            if expanded {
                InspectorCheckLog(state: state, scope: scope, number: pr.number, check: check)
                    .id(state.codeGitPRRevision[scope])
            }
        }
    }

    /// Puts the failed check and the end of its log into the composer as a fix request.
    private func instructCIFix(projectId: String, pr: CodeGitPullRequest, check: CodeGitCheckRun) {
        let tid = activeThread?.id
        let scope = CodeGitHistoryScope(projectId: projectId, threadId: tid)
        let revision = state.codeGitPRRevision[scope]
        Task {
            guard let response = await state.fetchCodeGitPRCILogs(projectId: projectId, threadId: tid, number: pr.number, check: check.name),
                  activeProject?.id == projectId, activeThread?.id == tid,
                  state.selectedCodeRepoId(for: projectId) == nil else { return }
            guard revision == state.codeGitPRRevision[scope], check.matchesLog(response) else {
                state.showError(L("Failed to load CI log."))
                return
            }
            let tail = response.log
                .split(separator: "\n", omittingEmptySubsequences: false)
                .suffix(80)
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var parts = [L("CI check `%2$@` on PR #%1$@ failed (%3$@). Please inspect the logs, find the root cause, and fix it.", pr.number, check.name, InspectorCheckSummary.label(for: check))]
            if let url = check.url, !url.isEmpty { parts.append(url) }
            if !tail.isEmpty { parts.append("```text\n\(tail)\n```") }
            state.insertCodeTextIntoComposer(parts.joined(separator: "\n\n"))
        }
    }

    // MARK: PR review threads

    /// Unresolved review threads grouped by `path:line`, in the order GitHub lists them.
    private static func groupedReviewThreads(_ threads: [CodeGitPRReviewThread]) -> [(location: String, threads: [CodeGitPRReviewThread])] {
        var groups: [(location: String, threads: [CodeGitPRReviewThread])] = []
        for thread in threads {
            let location = reviewLocation(thread)
            if let index = groups.firstIndex(where: { $0.location == location }) {
                groups[index].threads.append(thread)
            } else {
                groups.append((location, [thread]))
            }
        }
        return groups
    }

    private static func reviewLocation(_ thread: CodeGitPRReviewThread) -> String {
        thread.line.map { "\(thread.path):\($0)" } ?? thread.path
    }

    private static func reviewInstruction(prNumber: Int, threads: [CodeGitPRReviewThread]) -> String {
        let blocks = threads.map { thread -> String in
            let comments = thread.comments.map { "- \($0.author): \($0.body.trimmingCharacters(in: .whitespacesAndNewlines))" }
            return (["`\(reviewLocation(thread))`"] + comments).joined(separator: "\n")
        }
        return ([L("Please address the review comments on PR #%@ in the code.", prNumber)] + blocks).joined(separator: "\n\n")
    }

    @ViewBuilder
    private func reviewThreadsSection(projectId: String, pr: CodeGitPullRequest) -> some View {
        if let details = state.codeGitPRDetailsByProject[projectId], details.pr.number == pr.number, !details.reviewThreads.isEmpty {
            let unresolved = details.reviewThreads.filter { !$0.isResolved }
            let resolvedCount = details.reviewThreads.count - unresolved.count
            VStack(alignment: .leading, spacing: 8) {
                AnymorphDivider()
                HStack(spacing: 6) {
                    Button {
                        withAnimation(AnymorphMotion.fast) { showReviewThreads.toggle() }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: showReviewThreads ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(AnymorphColor.fgQuaternary)
                            Text(L("Review Comments"))
                                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                            if !unresolved.isEmpty { AnymorphBadge(L("%@ unresolved", unresolved.count)) }
                            if resolvedCount > 0 {
                                Text(L("%@ resolved", resolvedCount))
                                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, tabular: true)
                            }
                            Spacer(minLength: 4)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.morphPlain)
                    if !unresolved.isEmpty {
                        Button(L("Address All Unresolved")) {
                            state.insertCodeTextIntoComposer(Self.reviewInstruction(prNumber: pr.number, threads: unresolved))
                        }
                        .anymorphButton(size: .inline, appearance: .light)
                    }
                }
                if showReviewThreads {
                    if unresolved.isEmpty {
                        Text(L("All review threads are resolved."))
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    }
                    ForEach(Array(Self.groupedReviewThreads(unresolved).enumerated()), id: \.element.location) { index, group in
                        if index > 0 { AnymorphDivider() }
                        reviewThreadGroup(projectId: projectId, pr: pr, location: group.location, threads: group.threads)
                    }
                }
            }
        }
    }

    private func reviewThreadGroup(projectId: String, pr: CodeGitPullRequest, location: String, threads: [CodeGitPRReviewThread]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                guard let first = threads.first else { return }
                state.openCodeFileInReader(projectId: projectId, threadId: activeThread?.id, path: first.path, line: first.line)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                    Text(location)
                        .anymorphText(.caption, weight: .strong, color: AnymorphColor.fgPrimary, monospaced: true)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
            .help(L("Open file"))

            ForEach(threads) { thread in
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(thread.comments) { comment in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(comment.author)
                                .anymorphText(.caption, weight: .strong, color: AnymorphColor.fgSecondary)
                            Text(comment.body.trimmingCharacters(in: .whitespacesAndNewlines))
                                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgPrimary)
                                .lineLimit(8)
                                .textSelection(.enabled)
                        }
                    }
                    HStack(spacing: 6) {
                        Spacer(minLength: 4)
                        Button(L("Address")) {
                            state.insertCodeTextIntoComposer(Self.reviewInstruction(prNumber: pr.number, threads: [thread]))
                        }
                        .anymorphButton(size: .inline, appearance: .light)
                        Button(resolvingReviewThreads.contains(thread.id) ? L("Resolving…") : L("Resolve")) {
                            resolveReviewThread(projectId: projectId, pr: pr, thread: thread)
                        }
                        .anymorphButton(size: .inline, appearance: .ghost)
                        .disabled(resolvingReviewThreads.contains(thread.id))
                    }
                }
                .padding(.leading, 15)
            }
        }
    }

    private func resolveReviewThread(projectId: String, pr: CodeGitPullRequest, thread: CodeGitPRReviewThread) {
        resolvingReviewThreads.insert(thread.id)
        Task {
            _ = await state.replyCodeGitPR(
                projectId: projectId,
                threadId: activeThread?.id,
                number: pr.number,
                reviewThreadId: thread.id,
                body: "",
                resolve: true
            )
            resolvingReviewThreads.remove(thread.id)
        }
    }

    // MARK: Scope bar

    private func scopeBar(projectId: String) -> some View {
        HStack(spacing: 8) {
            AnymorphSegmentControl(
                items: InspectorDiffScope.allCases,
                selection: $diffScope,
                label: { $0.title }
            )
            .fixedSize()
            Spacer(minLength: 4)
            Button {
                runReview(projectId: projectId)
            } label: {
                HStack(spacing: 4) {
                    if state.isRunningCodeReview {
                        MorphAntigravityDots(dotSize: 2.0, spacing: 2.0)
                    } else {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .medium))
                    }
                    Text(L("AI Review"))
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                }
                .foregroundStyle(AnymorphColor.fgSecondary)
            }
            .anymorphButton(size: .inline, appearance: .ghost)
            .disabled(state.isRunningCodeReview)
            .help(diffScope == .branch ? L("Review branch changes with AI") : L("Review working tree changes with AI"))
            if isWide {
                AnymorphSegmentControl(
                    items: InspectorDiffLayout.allCases,
                    selection: $diffLayout,
                    label: { $0.title }
                )
                .fixedSize()
            }
        }
    }

    // MARK: Working tree

    @ViewBuilder
    private func workingTreeChanges(projectId: String, git: CodeGitStatus) -> some View {
        let tid = activeThread?.id
        let isSibling = state.selectedCodeRepoId(for: projectId) != nil
        let stagedFiles = git.files.filter { $0.staged == true }
        let unstagedFiles = git.files.filter { $0.unstaged == true || $0.untracked == true || ($0.staged != true && $0.unstaged != true) }

        if git.files.isEmpty {
            Text(L("No changed files."))
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                .padding(.top, 2)
        } else {
            if !stagedFiles.isEmpty {
                gitFileGroup(
                    title: L("Staged (%@)", stagedFiles.count),
                    files: stagedFiles,
                    mode: .staged,
                    projectId: projectId,
                    bulkLabel: L("Unstage All")
                ) {
                    Task { await state.unstageCodeGit(projectId: projectId, threadId: tid, all: true) }
                }
            }

            if !isSibling {
                commitBox(projectId: projectId, hasStaged: !stagedFiles.isEmpty)
                    .disabled(state.codeGitPendingMutations[projectId] != nil)
            }

            if !unstagedFiles.isEmpty {
                gitFileGroup(
                    title: L("Changes (%@)", unstagedFiles.count),
                    files: unstagedFiles,
                    mode: .unstaged,
                    projectId: projectId,
                    bulkLabel: L("Stage All")
                ) {
                    Task { await state.stageCodeGit(projectId: projectId, threadId: tid, all: true) }
                }
            }
        }
    }

    private func commitBox(projectId: String, hasStaged: Bool) -> some View {
        let trimmed = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let canCommit = !isCommitting && !trimmed.isEmpty && (hasStaged || amendCommit)
        return groupedPanel {
            HStack(spacing: 6) {
                AnymorphTextField(amendCommit ? L("Amended commit message…") : L("Commit message…"), text: $commitMessage, appearance: .outlined) {
                    submitCommit(projectId: projectId, hasStaged: hasStaged)
                }
                Button {
                    generateCommitMessage(projectId: projectId, stagedOnly: hasStaged)
                } label: {
                    HStack(spacing: 4) {
                        if isGeneratingCommitMessage {
                            MorphAntigravityDots(dotSize: 2.0, spacing: 2.0)
                        } else {
                            Image(systemName: "sparkles")
                                .font(.system(size: 11, weight: .medium))
                        }
                        Text(L("AI Message"))
                            .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                    }
                    .foregroundStyle(AnymorphColor.fgSecondary)
                }
                .anymorphButton(size: .inline, appearance: .ghost)
                .disabled(isGeneratingCommitMessage)
                .help(L("Generate commit message from changes"))
            }
            HStack(spacing: 8) {
                InspectorCheckbox(title: L("Amend last commit"), isOn: $amendCommit)
                Spacer(minLength: 4)
                if !hasStaged && !amendCommit {
                    Text(L("No staged files"))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary)
                }
                Button(isCommitting ? L("Committing…") : (amendCommit ? L("Amend Commit") : L("Commits"))) {
                    submitCommit(projectId: projectId, hasStaged: hasStaged)
                }
                .morphPill(.primary)
                .disabled(!canCommit)
            }
        }
    }

    private func generateCommitMessage(projectId: String, stagedOnly: Bool) {
        guard !isGeneratingCommitMessage else { return }
        isGeneratingCommitMessage = true
        Task {
            if let message = await state.generateCodeCommitMessage(projectId: projectId, threadId: activeThread?.id, stagedOnly: stagedOnly) {
                commitMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            isGeneratingCommitMessage = false
        }
    }

    private func submitCommit(projectId: String, hasStaged: Bool) {
        let msg = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !msg.isEmpty, !isCommitting, hasStaged || amendCommit else { return }
        isCommitting = true
        let amend = amendCommit
        Task {
            let ok = await state.commitCodeGitWithOptions(projectId: projectId, threadId: activeThread?.id, message: msg, amend: amend)
            if ok {
                commitMessage = ""
                amendCommit = false
                await state.refreshCodeGitPR(projectId: projectId, threadId: activeThread?.id)
            }
            isCommitting = false
        }
    }

    // MARK: Branch comparison

    @ViewBuilder
    private func branchChanges(projectId: String) -> some View {
        let git = activeGit
        if let diff = state.codeGitBranchDiffs[.init(projectId: projectId, threadId: activeThread?.id, base: branchDiffBase)] {
            let base = branchDiffBase ?? diff.baseBranch
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Menu {
                        InspectorBranchMenuItems(
                            title: L("Compare Base Branch"),
                            branches: (git?.branches ?? []).filter { $0 != diff.headBranch },
                            selected: base
                        ) { br in
                            branchDiffBase = br
                        }
                    } label: {
                        branchChip(base, prefix: "base")
                    }
                    .morphNativeMenuButton(name: "code-branch-diff-base")
                    .fixedSize()
                    Text("← \(diff.headBranch)")
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    AnymorphBadge("↑\(diff.ahead) ↓\(diff.behind)")
                        .help(L("%1$@ ahead · %2$@ behind base", diff.ahead, diff.behind))
                }
                if diff.files.isEmpty {
                    Text(L("No changed files compared to %@.", base))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                } else {
                    gitFileGroup(
                        title: L("Branch Changes (%1$@) · +%2$@ −%3$@", diff.files.count, diff.files.reduce(0) { $0 + $1.additions }, diff.files.reduce(0) { $0 + $1.deletions }),
                        files: diff.files,
                        mode: .branch,
                        projectId: projectId,
                        bulkLabel: nil,
                        bulkAction: nil
                    )
                }
            }
        } else {
            HStack(spacing: 8) {
                MorphAntigravityDots(dotSize: 2.2, spacing: 2.0)
                Text(L("Loading branch comparison…"))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
            }
        }
    }

    // MARK: Commit history

    @ViewBuilder
    private func commitHistory(projectId: String) -> some View {
        let scope = CodeGitHistoryScope(projectId: projectId, threadId: activeThread?.id)
        let commits = state.codeGitCommitLogs[scope] ?? []
        if commits.isEmpty {
            if state.codeGitCommitLogRequests[scope] != nil {
                HStack(spacing: 8) {
                    MorphAntigravityDots(dotSize: 2.2, spacing: 2.0)
                    Text(L("Loading commit history…"))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                }
            } else {
                Text(L("No commit history."))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
            }
        } else {
            LazyVStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    sectionTitle(L("Recent Commits (%@)", commits.count))
                    Spacer(minLength: 4)
                    if state.codeGitCommitLogRequests[scope] != nil {
                        MorphAntigravityDots(dotSize: 2.0, spacing: 2.0)
                    }
                }
                ForEach(commits) { commit in
                    commitCard(projectId: projectId, commit: commit)
                }
            }
        }
    }

    private func commitCard(projectId: String, commit: CodeGitCommitEntry) -> some View {
        let expanded = expandedCommits.contains(commit.sha)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                toggleCommit(projectId: projectId, sha: commit.sha)
            } label: {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(AnymorphColor.fgQuaternary)
                        .frame(width: 10)
                        .padding(.top, 3)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(commit.shortSha)
                                .anymorphText(.caption, weight: .strong, color: AnymorphColor.fgTertiary, monospaced: true)
                            Text(commit.subject)
                                .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                                .lineLimit(expanded ? nil : 1)
                        }
                        HStack(spacing: 6) {
                            Text("\(commit.author) · \(commit.relativeDate)")
                                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if let additions = commit.additions, let deletions = commit.deletions {
                                Text("+\(additions)")
                                    .anymorphText(.caption, weight: .emphasis, color: MorphSyntaxPalette.diffAddFg, tabular: true)
                                Text("−\(deletions)")
                                    .anymorphText(.caption, weight: .emphasis, color: MorphSyntaxPalette.diffRemoveFg, tabular: true)
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
            .help(commit.sha)

            if expanded {
                AnymorphDivider()
                commitFiles(projectId: projectId, sha: commit.sha)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                .fill(AnymorphColor.bgCard)
                .overlay(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous).strokeBorder(AnymorphColor.strokeLight, lineWidth: 1))
        )
        .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
    }

    @ViewBuilder
    private func commitFiles(projectId: String, sha: String) -> some View {
        if let diff = state.codeGitCommitDiffByKey["\(projectId)|\(sha)"], let hunksByPath = commitHunks[sha] {
            if diff.files.isEmpty {
                Text(L("No files changed in this commit."))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    .padding(10)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(diff.files.enumerated()), id: \.element.path) { index, file in
                        if index > 0 { AnymorphDivider() }
                        commitFileRow(projectId: projectId, sha: sha, file: file, hunks: hunksByPath[file.path] ?? [])
                    }
                }
            }
        } else {
            HStack(spacing: 6) {
                MorphAntigravityDots(dotSize: 2.0, spacing: 2.0)
                Text(L("Loading commit diff…"))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
            }
            .padding(10)
        }
    }

    private func commitFileRow(projectId: String, sha: String, file: CodeGitFileChange, hunks: [InspectorDiffHunk]) -> some View {
        let key = "C:\(sha):\(file.path)"
        let expanded = expandedFileKeys.contains(key)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if expanded {
                    expandedFileKeys.remove(key)
                } else {
                    expandedFileKeys.insert(key)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(AnymorphColor.fgQuaternary)
                        .frame(width: 10)
                    Text(file.status)
                        .anymorphText(.caption, weight: .strong, color: AnymorphColor.fgTertiary, monospaced: true)
                        .frame(width: 14, alignment: .leading)
                    Text(file.path)
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgPrimary, monospaced: true)
                        .lineLimit(1)
                        .truncationMode(.head)
                    Spacer(minLength: 4)
                    Text("+\(file.additions)")
                        .anymorphText(.caption, weight: .emphasis, color: MorphSyntaxPalette.diffAddFg, tabular: true)
                    Text("−\(file.deletions)")
                        .anymorphText(.caption, weight: .emphasis, color: MorphSyntaxPalette.diffRemoveFg, tabular: true)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
            .help(file.path)

            if expanded {
                AnymorphDivider()
                if hunks.isEmpty {
                    Text(L("No text diff to display."))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .padding(10)
                } else {
                    hunkList(path: file.path, hunks: hunks) { _ in [] }
                }
            }
        }
    }

    private func toggleCommit(projectId: String, sha: String) {
        if expandedCommits.contains(sha) {
            expandedCommits.remove(sha)
            return
        }
        expandedCommits.insert(sha)
        guard commitHunks[sha] == nil else { return }
        Task {
            if let diff = await state.loadCodeGitCommitDiff(projectId: projectId, threadId: activeThread?.id, sha: sha) {
                let cacheScope = "commit|\(projectId)|\(sha)"
                if let cached = InspectorParsedDiffCache.shared.get(scope: cacheScope, diff: diff.diff) {
                    commitHunks[sha] = cached
                } else {
                    let rawDiff = diff.diff
                    let parsed = await Task.detached(priority: .userInitiated) {
                        InspectorDiffParser.parseFiles(diff: rawDiff)
                    }.value
                    InspectorParsedDiffCache.shared.set(parsed, scope: cacheScope, diff: rawDiff)
                    commitHunks[sha] = parsed
                }
            } else {
                expandedCommits.remove(sha)
            }
        }
    }

    // MARK: AI code review

    private func runReview(projectId: String) {
        let scope = diffScope == .branch ? "branch" : "working"
        let base = branchDiffBase
        showReviewResult = true
        Task {
            _ = await state.runCodeGitReview(projectId: projectId, threadId: activeThread?.id, scope: scope, baseBranch: base)
        }
    }

    @ViewBuilder
    private func reviewResultSection(projectId: String) -> some View {
        if let result = state.codeReviewResultByProject[projectId] {
            reviewCard(projectId: projectId, result: result)
        } else if state.isRunningCodeReview {
            HStack(spacing: 8) {
                MorphAntigravityDots(dotSize: 2.2, spacing: 2.0)
                Text(L("AI is reviewing changes…"))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
            }
        }
    }

    private func reviewCard(projectId: String, result: CodeReviewResponse) -> some View {
        let findings = result.findings.sorted { Self.severityRank($0.severity) < Self.severityRank($1.severity) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(AnymorphMotion.fast) { showReviewResult.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showReviewResult ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(AnymorphColor.fgQuaternary)
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AnymorphColor.fgSecondary)
                        Text(L("AI Review"))
                            .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                        AnymorphBadge(result.scope == "branch" ? L("Branch") : L("Working Tree"))
                        AnymorphBadge(findings.isEmpty ? L("No Issues") : L("%@ items", findings.count))
                        if state.isRunningCodeReview {
                            MorphAntigravityDots(dotSize: 2.0, spacing: 2.0)
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                if !findings.isEmpty {
                    Button(L("Fix All")) {
                        state.insertCodeTextIntoComposer(Self.reviewFixInstruction(findings))
                    }
                    .anymorphButton(size: .inline, appearance: .light)
                }
                Button {
                    state.codeReviewResultByProject[projectId] = nil
                } label: {
                    MorphLucideIcon(.x, size: 11)
                }
                .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                .help(L("Close review results"))
            }

            if showReviewResult {
                let summary = result.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                if !summary.isEmpty {
                    Text(summary)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
                        .textSelection(.enabled)
                }
                ForEach(findings) { finding in
                    AnymorphDivider()
                    reviewFindingRow(projectId: projectId, finding: finding)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                .fill(AnymorphColor.bgCard)
                .overlay(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous).strokeBorder(AnymorphColor.strokeLight, lineWidth: 1))
        )
    }

    private func reviewFindingRow(projectId: String, finding: CodeReviewFinding) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                AnymorphBadge(Self.severityLabel(finding.severity))
                Text(finding.title)
                    .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                    .lineLimit(3)
                Spacer(minLength: 0)
            }
            if !finding.file.isEmpty {
                Button {
                    state.openCodeFileInReader(projectId: projectId, threadId: activeThread?.id, path: finding.file, line: finding.line)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.text")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(AnymorphColor.fgTertiary)
                        Text(Self.findingLocation(finding))
                            .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary, monospaced: true)
                            .lineLimit(1)
                            .truncationMode(.head)
                            .underline()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .help(L("Open file"))
            }
            if !finding.detail.isEmpty {
                Text(finding.detail)
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
                    .textSelection(.enabled)
            }
            if let suggestion = finding.suggestion?.trimmingCharacters(in: .whitespacesAndNewlines), !suggestion.isEmpty {
                Text(suggestion)
                    .font(AnymorphFonts.font(.caption, weight: .base, monospaced: true))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous).fill(AnymorphColor.bgGrouped))
            }
            HStack {
                Spacer(minLength: 4)
                Button(L("Fix")) {
                    state.insertCodeTextIntoComposer(Self.reviewFixInstruction([finding]))
                }
                .anymorphButton(size: .inline, appearance: .light)
            }
        }
    }

    static func severityRank(_ severity: String) -> Int {
        switch severity.lowercased() {
        case "critical", "blocker": return 0
        case "high", "major", "error": return 1
        case "medium", "moderate", "warning": return 2
        default: return 3
        }
    }

    static func severityLabel(_ severity: String) -> String {
        switch severityRank(severity) {
        case 0: return L("Critical")
        case 1: return L("High")
        case 2: return L("Medium")
        default: return L("Low")
        }
    }

    static func findingLocation(_ finding: CodeReviewFinding) -> String {
        finding.line.map { "\(finding.file):\($0)" } ?? finding.file
    }

    static func reviewFixInstruction(_ findings: [CodeReviewFinding]) -> String {
        let blocks = findings.map { finding -> String in
            var lines = ["[\(severityLabel(finding.severity))] \(finding.title)"]
            if !finding.file.isEmpty { lines.append(L("- Location: `%@`", findingLocation(finding))) }
            if !finding.detail.isEmpty { lines.append(L("- Details: %@", finding.detail)) }
            if let suggestion = finding.suggestion?.trimmingCharacters(in: .whitespacesAndNewlines), !suggestion.isEmpty {
                lines.append(L("- Suggestion: %@", suggestion))
            }
            return lines.joined(separator: "\n")
        }
        return ([L("Please fix the following items from the AI code review.")] + blocks).joined(separator: "\n\n")
    }

    // MARK: File groups & diffs

    enum FileGroupMode {
        case staged, unstaged, branch

        var keyPrefix: String {
            switch self {
            case .staged: return "S"
            case .unstaged: return "U"
            case .branch: return "B"
            }
        }
    }

    private func gitFileGroup(
        title: String,
        files: [CodeGitFileChange],
        mode: FileGroupMode,
        projectId: String,
        bulkLabel: String?,
        bulkAction: (() -> Void)?
    ) -> some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            HStack {
                sectionTitle(title)
                Spacer()
                if state.selectedCodeRepoId(for: projectId) == nil, let bulkLabel, let bulkAction {
                    Button(bulkLabel, action: bulkAction)
                        .buttonStyle(.morphPlain)
                        .disabled(state.codeGitPendingMutations[projectId] != nil)
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                }
            }

            ForEach(files) { file in
                gitFileCard(file: file, mode: mode, projectId: projectId)
            }
        }
    }

    private func gitFileCard(file: CodeGitFileChange, mode: FileGroupMode, projectId: String) -> some View {
        let key = "\(mode.keyPrefix):\(file.path)"
        let expanded = expandedFileKeys.contains(key)
        let tid = activeThread?.id
        let isSibling = state.selectedCodeRepoId(for: projectId) != nil
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    if expanded { expandedFileKeys.remove(key) } else { expandedFileKeys.insert(key) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(AnymorphColor.fgQuaternary)
                            .frame(width: 10)
                        Text(file.status)
                            .anymorphText(.caption, weight: .strong, color: AnymorphColor.fgTertiary, monospaced: true)
                            .frame(width: 14, alignment: .leading)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(URL(fileURLWithPath: file.path).lastPathComponent)
                                .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                                .lineLimit(1)
                            let dir = (file.path as NSString).deletingLastPathComponent
                            if expanded, !dir.isEmpty {
                                Text(dir)
                                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, monospaced: true)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                            }
                        }
                        Spacer(minLength: 4)
                        if file.additions > 0 || file.deletions > 0 {
                            HStack(spacing: 4) {
                                Text("+\(file.additions)")
                                    .anymorphText(.caption, weight: .emphasis, color: MorphSyntaxPalette.diffAddFg, tabular: true)
                                Text("−\(file.deletions)")
                                    .anymorphText(.caption, weight: .emphasis, color: MorphSyntaxPalette.diffRemoveFg, tabular: true)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .help(file.path)

                if !isSibling {
                    Button {
                        state.openCodeFileInReader(projectId: projectId, threadId: tid, path: file.path, line: nil)
                    } label: {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                    .help(L("Open file"))

                    switch mode {
                    case .staged:
                        Button {
                            Task { await state.unstageCodeGit(projectId: projectId, threadId: tid, path: file.path) }
                        } label: {
                            Image(systemName: "minus")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                        .help(L("Unstage"))
                        .disabled(state.codeGitPendingMutations[projectId] != nil)
                    case .unstaged:
                        Button {
                            Task { await state.stageCodeGit(projectId: projectId, threadId: tid, path: file.path) }
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                        .help(L("Stage"))
                        .disabled(state.codeGitPendingMutations[projectId] != nil)

                        Button {
                            Task { await state.revertCodeFile(projectId: projectId, threadId: tid, path: file.path) }
                        } label: {
                            MorphLucideIcon(.undo, size: 12)
                        }
                        .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                        .help(L("Discard file changes"))
                        .disabled(state.codeGitPendingMutations[projectId] != nil)
                    case .branch:
                        EmptyView()
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            if expanded {
                AnymorphDivider()
                switch mode {
                case .staged, .unstaged:
                    workingTreeDiff(projectId: projectId, path: file.path, staged: mode == .staged)
                case .branch:
                    branchFileDiff(path: file.path)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                .fill(AnymorphColor.bgCard)
                .overlay(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous).strokeBorder(AnymorphColor.strokeLight, lineWidth: 1))
        )
        .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
    }

    private func workingTreeDiff(projectId: String, path: String, staged: Bool) -> some View {
        let tid = activeThread?.id
        let key = state.codeGitDiffKey(projectId: projectId, threadId: tid, path: path, staged: staged)
        let generation = state.codeGitDiffGeneration[projectId]
        return workingTreeDiffContent(projectId: projectId, threadId: tid, path: path, staged: staged, key: key)
            .task(id: "\(isActiveTab)|\(key)|\(generation?.uuidString ?? "")") {
                guard isActiveTab, state.codeGitFileDiffs[key] == nil else { return }
                await state.fetchCodeGitFileDiff(projectId: projectId, threadId: tid, path: path, staged: staged, key: key, generation: generation)
            }
    }

    @ViewBuilder
    private func workingTreeDiffContent(projectId: String, threadId: String?, path: String, staged: Bool, key: String) -> some View {
        if let fileDiff = state.codeGitFileDiffs[key] {
            if fileDiff.hunks.isEmpty {
                Text(L("No text diff to display."))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    .padding(10)
            } else {
                let isPrimary = state.selectedCodeRepoId(for: projectId) == nil
                let canAct = isPrimary && state.codeGitPendingMutations[projectId] == nil
                hunkList(path: path, hunks: fileDiff.hunks.map(InspectorDiffHunk.init(gitHunk:)), allowsReview: isPrimary) { hunk in
                    guard canAct, fileDiff.hunks.indices.contains(hunk.index),
                          let proof = fileDiff.hunks[hunk.index].hunkProof, !proof.isEmpty else { return [] }
                    if staged {
                        return [
                            InspectorHunkAction(id: "unstage", title: L("Unstage__v2"), isProminent: false) {
                                Task { await state.unstageCodeGit(projectId: projectId, threadId: threadId, path: path, hunkIndex: hunk.index, hunkProof: proof) }
                            },
                        ]
                    }
                    return [
                        InspectorHunkAction(id: "stage", title: L("Stage"), isProminent: true) {
                            Task { await state.stageCodeGit(projectId: projectId, threadId: threadId, path: path, hunkIndex: hunk.index, hunkProof: proof) }
                        },
                        InspectorHunkAction(id: "discard", title: L("Revert"), isProminent: false) {
                            Task { await state.discardCodeGitHunk(projectId: projectId, threadId: threadId, path: path, hunkIndex: hunk.index, hunkProof: proof) }
                        },
                    ]
                }
            }
        } else if state.codeGitFileDiffFailures.contains(key) {
            Text(L("Couldn't load diff."))
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                .padding(10)
        } else {
            HStack(spacing: 6) {
                MorphAntigravityDots(dotSize: 2.0, spacing: 2.0)
                Text(L("Loading Diff…"))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
            }
            .padding(10)
        }
    }

    @ViewBuilder
    private func branchFileDiff(path: String) -> some View {
        if let hunks = branchHunks[path], !hunks.isEmpty {
            hunkList(path: path, hunks: hunks) { _ in [] }
        } else {
            Text(L("No text diff to display."))
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                .padding(10)
        }
    }

    private func hunkList(path: String, hunks: [InspectorDiffHunk], allowsReview: Bool = true, actions: @escaping (InspectorDiffHunk) -> [InspectorHunkAction]) -> some View {
        let language = MorphSyntaxHighlighter.detectLanguage(hint: nil, filePath: path)
        let layout = effectiveDiffLayout
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(hunks) { hunk in
                InspectorHunkView(
                    hunk: hunk,
                    path: path,
                    language: language,
                    layout: layout,
                    actions: actions(hunk),
                    allowsReview: allowsReview
                ) { lineRange, snippet, instruction in
                    state.insertReviewCommentIntoComposer(path: path, lineRange: lineRange, diffSnippet: snippet, instruction: instruction)
                }
                .equatable()
                if hunk.id != hunks.last?.id {
                    AnymorphDivider()
                }
            }
        }
    }

}

// MARK: - 2. Files (Workspace Tree + Artifacts)

/// Isolated Files inspector tab owning its own tree expansion and directory-sort state so expanding folders or
/// switching tree/artifacts mode never invalidates sibling mounted inspector tabs.
private struct MorphCodeInspectorFilesPane: View {
    @Bindable var state: MorphAppState
    let activeProject: CodeProject?
    let activeThread: CodeThread?
    let showDeveloperInspector: Bool
    let isActiveTab: Bool
    @Binding var lightboxImage: MorphLightboxImageItem?
    let onOpenArtifact: (CodeArtifact) -> Void

    @State private var filesMode: InspectorFilesMode = .artifacts
    @State private var expandedTreeKeys: Set<String> = []
    @State private var treeDirCache = InspectorTreeDirectoryCache()

    private struct TreeRow: Identifiable {
        let id: String
        let entry: CodeWorkspaceTreeEntry?
        let depth: Int
        var loadingPath: String? = nil
    }

    var body: some View {
        let activeMode: InspectorFilesMode = showDeveloperInspector ? filesMode : .artifacts
        VStack(spacing: 0) {
            if showDeveloperInspector {
                HStack(spacing: 8) {
                    AnymorphSegmentControl(
                        items: InspectorFilesMode.allCases,
                        selection: $filesMode,
                        label: { $0.title }
                    )
                    .fixedSize()
                    Spacer(minLength: 4)
                    if activeMode == .tree, let pid = activeProject?.id {
                        if state.isLoadingCodeTree {
                            MorphAntigravityDots(dotSize: 2.0, spacing: 2.0)
                        }
                        Button {
                            reloadTree(projectId: pid)
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(AnymorphColor.fgSecondary)
                        }
                        .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                        .help(L("Refresh file list"))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }

            ScrollView {
                Group {
                    switch activeMode {
                    case .tree:
                        fileTree
                    case .artifacts:
                        artifactsPane
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, showDeveloperInspector ? 0 : 12)
                .padding(.bottom, 14)
            }
            .scrollIndicators(.never)
        }
        .onChange(of: state.codeInspectorFileTreeRequest) { _, _ in
            filesMode = .tree
        }
        .onChange(of: showDeveloperInspector) { _, isDev in
            if !isDev {
                filesMode = .artifacts
            }
        }
        .task(id: "\(isActiveTab)|\(activeProject?.id ?? "")|\(activeThread?.id ?? "")|\(activeMode.rawValue)|\(state.localBridgeOnline)") {
            guard isActiveTab, activeMode == .tree, let pid = activeProject?.id else { return }
            let tid = activeThread?.id
            let rootKey = state.workspaceTreeKey(projectId: pid, threadId: tid, path: "")
            if state.codeWorkspaceTreeByKey[rootKey] == nil,
               !state.codeWorkspaceTreeLoadingKeys.contains(rootKey) {
                await state.loadCodeWorkspaceTree(projectId: pid, threadId: tid, path: "")
                treeDirCache.markLoaded(rootKey)
            }
        }
    }

    @ViewBuilder
    private var fileTree: some View {
        if let pid = activeProject?.id {
            let tid = activeThread?.id
            let rootKey = state.workspaceTreeKey(projectId: pid, threadId: tid, path: "")
            let rootState = CodeWorkspaceTreeNodeState.resolve(
                hasEntries: state.codeWorkspaceTreeByKey[rootKey] != nil,
                isLoading: state.codeWorkspaceTreeLoadingKeys.contains(rootKey),
                loadError: state.codeWorkspaceTreeErrorByKey[rootKey]
            )
            switch rootState {
            case .loading:
                HStack(spacing: 8) {
                    MorphAntigravityDots(dotSize: 2.2, spacing: 2.0)
                    Text(L("Loading files…"))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            case .failed(let message):
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("Failed to load files."))
                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgSecondary)
                    if let message, !message.isEmpty {
                        Text(message)
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                            .lineLimit(2)
                    }
                    Button(L("Retry")) {
                        Task { await state.loadCodeWorkspaceTree(projectId: pid, threadId: tid, path: "") }
                    }
                    .morphPill(.secondary, height: 24)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            case .loaded:
                let rows = visibleTreeRows(projectId: pid, threadId: tid)
                if rows.isEmpty {
                    Text(L("No files in this folder."))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in
                            treeRow(row, projectId: pid, threadId: tid)
                        }
                    }
                }
            }
        } else {
            Text(L("Select a project to view files."))
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func visibleTreeRows(projectId: String, threadId: String?) -> [TreeRow] {
        var out: [TreeRow] = []
        func append(path: String, depth: Int) {
            let key = state.workspaceTreeKey(projectId: projectId, threadId: threadId, path: path)
            guard let entries = state.codeWorkspaceTreeByKey[key] else {
                out.append(TreeRow(id: "loading:\(key)", entry: nil, depth: depth, loadingPath: path))
                return
            }
            let sorted = treeDirCache.sortedEntries(for: key, entries: entries)
            for entry in sorted {
                out.append(TreeRow(id: entry.path, entry: entry, depth: depth))
                if entry.isDir, expandedTreeKeys.contains(state.workspaceTreeKey(projectId: projectId, threadId: threadId, path: entry.path)) {
                    append(path: entry.path, depth: depth + 1)
                }
            }
        }
        append(path: "", depth: 0)
        return out
    }

    @ViewBuilder
    private func treeRow(_ row: TreeRow, projectId: String, threadId: String?) -> some View {
        let indent = CGFloat(row.depth) * 14
        if let entry = row.entry {
            let key = state.workspaceTreeKey(projectId: projectId, threadId: threadId, path: entry.path)
            let expanded = entry.isDir && expandedTreeKeys.contains(key)
            HStack(spacing: 6) {
                Button {
                    if entry.isDir {
                        toggleDirectory(entry, projectId: projectId, threadId: threadId)
                    } else {
                        state.openCodeFileInReader(projectId: projectId, threadId: threadId, path: entry.path, line: nil, preview: true)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Group {
                            if entry.isDir {
                                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(AnymorphColor.fgQuaternary)
                            } else {
                                Color.clear
                            }
                        }
                        .frame(width: 10, height: 10)
                        Image(systemName: Self.fileIcon(for: entry, expanded: expanded))
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(entry.isDir ? AnymorphColor.fgSecondary : AnymorphColor.fgTertiary)
                            .frame(width: 14)
                        Text(entry.name)
                            .anymorphText(.footnote, weight: entry.isDir ? .emphasis : .base, color: AnymorphColor.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        if !entry.isDir, let size = entry.sizeBytes {
                            Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, tabular: true)
                                .lineLimit(1)
                        }
                    }
                    .padding(.leading, indent)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .help(entry.path)

                Button {
                    insertMention(entry.path)
                } label: {
                    Text("@")
                        .anymorphText(.caption, weight: .strong, color: AnymorphColor.fgSecondary, monospaced: true)
                }
                .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                .help(L("Add @%@ to composer", entry.path))
            }
            .padding(.vertical, 2)
            .padding(.horizontal, 4)
            .background(RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous).fill(Color.clear))
            .contextMenu {
                if !entry.isDir {
                    Button(L("Open file")) {
                        state.openCodeFileInReader(projectId: projectId, threadId: threadId, path: entry.path, line: nil)
                    }
                    if state.isLocalCodeProject(projectId) {
                        Button(L("Reveal in Finder")) {
                            if let localURL = state.resolveLocalCodeFileURL(
                                source: entry.path,
                                projectId: projectId,
                                threadId: threadId,
                                isLocal: true
                            ) {
                                NSWorkspace.shared.activateFileViewerSelecting([localURL])
                            }
                        }
                    }
                }
                Button(L("Add @Mention to Composer")) { insertMention(entry.path) }
            }
        } else {
            let path = row.loadingPath ?? ""
            let key = state.workspaceTreeKey(projectId: projectId, threadId: threadId, path: path)
            let nodeState = CodeWorkspaceTreeNodeState.resolve(
                hasEntries: false,
                isLoading: state.codeWorkspaceTreeLoadingKeys.contains(key),
                loadError: state.codeWorkspaceTreeErrorByKey[key]
            )
            HStack(spacing: 6) {
                switch nodeState {
                case .loading, .loaded:
                    MorphAntigravityDots(dotSize: 1.8, spacing: 1.8)
                    Text(L("Loading…"))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                case .failed:
                    Text(L("Failed to load folder."))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    Button(L("Retry")) {
                        Task { await state.loadCodeWorkspaceTree(projectId: projectId, threadId: threadId, path: path) }
                    }
                    .morphPill(.secondary, height: 20)
                }
            }
            .padding(.leading, indent + 20)
            .padding(.vertical, 3)
        }
    }

    private func toggleDirectory(_ entry: CodeWorkspaceTreeEntry, projectId: String, threadId: String?) {
        let key = state.workspaceTreeKey(projectId: projectId, threadId: threadId, path: entry.path)
        if expandedTreeKeys.contains(key) {
            expandedTreeKeys.remove(key)
            return
        }
        expandedTreeKeys.insert(key)
        // Skip redundant directory reloads within a 15s TTL when cached entries are already present.
        if state.codeWorkspaceTreeByKey[key] != nil && treeDirCache.isFresh(key, ttl: 15) {
            return
        }
        Task {
            await state.loadCodeWorkspaceTree(projectId: projectId, threadId: threadId, path: entry.path)
            treeDirCache.markLoaded(key)
        }
    }

    private func reloadTree(projectId: String) {
        let tid = activeThread?.id
        let prefix = state.workspaceTreeKey(projectId: projectId, threadId: tid, path: "")
        let expandedPaths = expandedTreeKeys
            .filter { $0.hasPrefix(prefix) }
            .map { String($0.dropFirst(prefix.count)) }
            .filter { !$0.isEmpty }
        let pathsToLoad = [""] + expandedPaths
        let state = self.state
        let treeDirCache = self.treeDirCache
        let items: [(path: String, key: String)] = pathsToLoad.map {
            ($0, state.workspaceTreeKey(projectId: projectId, threadId: tid, path: $0))
        }
        Task { @MainActor in
            await withTaskGroup(of: String.self) { group in
                for item in items {
                    let path = item.path
                    let key = item.key
                    group.addTask {
                        await state.loadCodeWorkspaceTree(projectId: projectId, threadId: tid, path: path)
                        return key
                    }
                }
                for await loadedKey in group {
                    treeDirCache.markLoaded(loadedKey)
                }
            }
        }
    }

    private func insertMention(_ path: String) {
        let mention = "@\(path) "
        if state.codeComposerText.isEmpty || state.codeComposerText.hasSuffix(" ") || state.codeComposerText.hasSuffix("\n") {
            state.codeComposerText += mention
        } else {
            state.codeComposerText += " " + mention
        }
    }

    static func fileIcon(for entry: CodeWorkspaceTreeEntry, expanded: Bool) -> String {
        if entry.isDir { return expanded ? "folder.fill" : "folder" }
        let ext = (entry.ext ?? (entry.name as NSString).pathExtension).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        switch ext {
        case "swift": return "swift"
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "svg", "ico": return "photo"
        case "md", "mdx", "markdown", "txt", "rtf": return "doc.plaintext"
        case "json", "yaml", "yml", "toml", "plist", "xml": return "curlybraces"
        case "pdf": return "doc.richtext"
        case "zip", "gz", "tar": return "archivebox"
        case "sh", "zsh", "bash": return "terminal"
        default: return "doc.text"
        }
    }

    private var artifactsPane: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            Text(L("Docs · Images · Artifacts"))
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)

            let items = state.codeArtifacts.filter { art in
                guard let pid = activeProject?.id else { return true }
                return art.projectId == pid
            }

            if items.isEmpty {
                Text(L("No artifacts have been created in this project yet."))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
            } else {
                ForEach(items) { art in
                    let isImage = art.kind == "image" || art.mimeType.lowercased().hasPrefix("image/")
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Image(systemName: isImage ? "photo" : "doc.text")
                                .font(.system(size: 14, weight: .regular))
                                .foregroundStyle(AnymorphColor.fgSecondary)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(art.name)
                                    .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
                                    .lineLimit(1)
                                Text(art.filePath)
                                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if !isImage {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(AnymorphColor.fgQuaternary)
                            }
                        }
                        if isImage {
                            let src = art.contentUrl ?? "/v1/code/artifacts/\(art.id)/content"
                            let imageArtifacts = items.filter { $0.kind == "image" || $0.mimeType.lowercased().hasPrefix("image/") }
                            MorphInlineImageView(
                                source: src,
                                alt: "",
                                maxHeight: 180,
                                loader: { s in
                                    await state.loadCodeFileData(
                                        source: s,
                                        projectId: art.projectId,
                                        threadId: art.threadId,
                                        isLocal: state.isLocalCodeProject(art.projectId)
                                    )
                                },
                                onTap: { _, data in
                                    if imageArtifacts.count > 1,
                                       let tappedIndex = imageArtifacts.firstIndex(where: { $0.id == art.id }) {
                                        let appState = state
                                        let slides = imageArtifacts.map { candidate -> MorphLightboxImageSlide in
                                            let isTapped = candidate.id == art.id
                                            let candidateSrc = candidate.contentUrl ?? "/v1/code/artifacts/\(candidate.id)/content"
                                            let candidateProjectId = candidate.projectId
                                            let candidateThreadId = candidate.threadId
                                            let candidateIsLocal = appState.isLocalCodeProject(candidate.projectId)
                                            return MorphLightboxImageSlide(
                                                id: "artifact:\(candidate.id)",
                                                title: candidate.name,
                                                data: isTapped ? data : nil,
                                                loadData: isTapped ? nil : { @Sendable in
                                                    await MorphInlineImageView.resolveSendableData(source: candidateSrc) { s in
                                                        await appState.loadCodeFileData(
                                                            source: s,
                                                            projectId: candidateProjectId,
                                                            threadId: candidateThreadId,
                                                            isLocal: candidateIsLocal,
                                                            preferPreview: true
                                                        )
                                                    }
                                                },
                                                loadOriginal: { @Sendable in
                                                    await MorphInlineImageView.resolveSendableData(source: candidateSrc) { s in
                                                        await appState.loadCodeFileData(
                                                            source: s,
                                                            projectId: candidateProjectId,
                                                            threadId: candidateThreadId,
                                                            isLocal: candidateIsLocal,
                                                            preferPreview: false
                                                        )
                                                    }
                                                }
                                            )
                                        }
                                        lightboxImage = MorphLightboxImageItem(slides: slides, initialIndex: tappedIndex)
                                    } else {
                                        lightboxImage = MorphLightboxImageItem(title: art.name, data: data)
                                    }
                                }
                            )
                        } else if let preview = art.previewText, !preview.isEmpty {
                            Text(preview)
                                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
                                .lineLimit(5)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous).fill(AnymorphColor.bgGrouped))
                        }
                    }
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous)
                            .fill(AnymorphColor.bgCard)
                            .overlay(RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous).strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
                    )
                    .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous))
                    .morphPointerCursor(!isImage)
                    .onTapGesture {
                        guard !isImage else { return }
                        onOpenArtifact(art)
                    }
                    .accessibilityElement(children: isImage ? .contain : .combine)
                    .accessibilityAddTraits(isImage ? [] : .isButton)
                }
            }
        }
    }
}

// MARK: - 3. Interactive Terminal Tabs

/// Isolated Terminal inspector tab owning its own search/log disclosure state and reading per-terminal
/// `CodeTerminalBox` state so typing in terminal search or PTY output on other tabs never wakes sibling panes.
private struct MorphCodeInspectorTerminalPane: View {
    @Bindable var state: MorphAppState
    let tab: CodeInspectorTab
    let activeProject: CodeProject?
    let activeThread: CodeThread?
    let isWide: Bool
    let isActiveTab: Bool
    @Environment(\.openURL) private var openURL

    @State private var showAgentLog = false
    @State private var showTerminalSearch = false
    @State private var terminalSearchQuery = ""
    @State private var terminalSearchIndex = 0

    private var activeWorkDir: String? {
        if let wt = activeThread?.worktreePath, !wt.isEmpty { return wt }
        return activeProject?.workspacePath
    }

    private func toolLabel(_ title: String, icon: String, detail: String? = nil, showsChevron: Bool = false) -> some View {
        MorphCodeInspectorView.toolLabel(title, icon: icon, detail: detail, showsChevron: showsChevron)
    }

    var body: some View {
        let pid = activeProject?.id ?? ""
        let threadId = activeThread?.id
        let sessionKey = pid.isEmpty ? "" : state.codeTerminalSessionKey(forTabId: tab.id, projectId: pid, threadId: threadId)
        let session = state.codeTerminalSessions[sessionKey]

        VStack(spacing: 0) {
            terminalActionBar(session: session, sessionKey: sessionKey, projectId: pid, threadId: threadId)

            if pid.isEmpty {
                Text(L("Select a project to open Terminal."))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(14)
            } else {
                InspectorTerminalArea(
                    state: state,
                    primaryKey: sessionKey,
                    splitKey: state.codeTerminalSplitKeyByPrimary[sessionKey],
                    projectId: pid,
                    threadId: threadId,
                    isWide: isWide,
                    isActive: isActiveTab,
                    isSearchVisible: $showTerminalSearch,
                    query: $terminalSearchQuery,
                    activeIndex: $terminalSearchIndex,
                    onOpenURL: { url in openTerminalURL(url, projectId: pid, threadId: threadId) },
                    onOpenFileLink: { path, line in openTerminalFile(path: path, line: line, projectId: pid, threadId: threadId) }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            InspectorTerminalAgentLogSection(
                state: state,
                threadId: threadId,
                isActiveTab: isActiveTab,
                showAgentLog: $showAgentLog
            )
        }
        .onChange(of: isActiveTab) { _, active in
            if !active {
                showTerminalSearch = false
                terminalSearchQuery = ""
            }
        }
        .task(id: "terminal|\(isActiveTab)|\(sessionKey)") {
            guard isActiveTab, !pid.isEmpty, !sessionKey.isEmpty else { return }
            if state.codeProjectScriptsByProject[pid] == nil {
                await state.refreshCodeProjectScripts(projectId: pid)
            }
            let cursor = state.codeTerminalBox(for: sessionKey).cursor
            await state.ensureCodeTerminalSession(
                sessionKey: sessionKey,
                projectId: pid,
                threadId: threadId,
                cols: cursor?.columns ?? 100,
                rows: cursor?.rows ?? 28
            )
        }
        #if DEBUG
        .onChange(of: MorphInspectorQA.shared.terminalSearch) { _, query in
            guard let query, isActiveTab else { return }
            MorphInspectorQA.shared.terminalSearch = nil
            terminalSearchQuery = query
            showTerminalSearch = true
        }
        #endif
    }

    /// Opens a link clicked in the terminal: local dev servers in a browser tab, web pages in the browser, files in
    /// a file tab.
    private func openTerminalURL(_ url: URL, projectId: String, threadId: String?) {
        if url.isFileURL {
            openTerminalFile(path: url.path, line: nil, projectId: projectId, threadId: threadId)
            return
        }
        let host = (url.host() ?? "").lowercased()
        if ["localhost", "127.0.0.1", "0.0.0.0", "::1", "[::1]"].contains(host) {
            let normalized = MorphWebPreviewView.normalizedURL(url.absoluteString)?.absoluteString ?? url.absoluteString
            state.codePreviewURLByProject[projectId] = normalized
            state.openCodeBrowserTab(url: normalized)
            return
        }
        openURL(url)
    }

    private func openTerminalFile(path: String, line: Int?, projectId: String, threadId: String?) {
        var relative = path
        if let root = activeWorkDir, relative.hasPrefix(root + "/") {
            relative = String(relative.dropFirst(root.count + 1))
        }
        if relative.hasPrefix("./") {
            relative = String(relative.dropFirst(2))
        }
        state.openCodeFileInReader(projectId: projectId, threadId: threadId, path: relative, line: line)
    }

    private func terminalActionBar(session: CodeTerminalSession?, sessionKey: String, projectId: String, threadId: String?) -> some View {
        let scripts = state.codeProjectScriptsByProject[projectId] ?? []
        let running = session?.running == true
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Text(session.map { URL(fileURLWithPath: $0.shell).lastPathComponent } ?? "shell")
                    .anymorphText(.caption, weight: .strong, color: AnymorphColor.fgPrimary, monospaced: true)
                    .fixedSize()
                if let cwd = session?.cwd ?? activeWorkDir {
                    Text(URL(fileURLWithPath: cwd).lastPathComponent)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                        .lineLimit(1)
                        .fixedSize()
                }
                if let code = session?.exitCode, !running {
                    AnymorphBadge(L("exit %@", code))
                        .fixedSize()
                }

                let configError = state.codeProjectConfigByProject[projectId]?.configError ?? ""
                if !scripts.isEmpty || !configError.isEmpty {
                    Menu {
                        Section(L("Project Scripts")) {
                            if !configError.isEmpty {
                                // A menu row doesn't wrap, so a long error shows its first line.
                                Text(L("morph.json config error"))
                                Text(morphMenuLine(configError))
                            }
                            ForEach(scripts) { script in
                                Button {
                                    Task {
                                        await state.sendCodeTerminalInput(sessionKey: sessionKey, projectId: projectId, data: script.command + "\r")
                                        state.openCodeScriptPreviewIfNeeded(projectId: projectId, scriptId: script.id)
                                    }
                                } label: {
                                    Label(script.name, systemImage: "play")
                                    Text(morphMenuLine(script.command))
                                }
                                .badge(script.isFromRepoConfig ? Text(verbatim: "morph.json") : nil)
                                .disabled(!running)
                            }
                        }
                    } label: {
                        toolLabel(L("Scripts"), icon: "play", showsChevron: true)
                    }
                    .morphNativeMenuButton(name: "code-terminal-scripts")
                    .fixedSize()
                    .disabled(projectId.isEmpty)
                }

                Button {
                    state.sendTerminalOutputToAgent(sessionKey: sessionKey)
                } label: {
                    toolLabel(L("Send to Agent"), icon: "paperplane")
                }
                .buttonStyle(.morphPlain)
                .fixedSize()
                .disabled(sessionKey.isEmpty)
                .help(L("Insert recent Terminal output into composer"))

                Button {
                    guard !sessionKey.isEmpty else { return }
                    state.clearCodeTerminalOutput(sessionKey: sessionKey)
                    if running {
                        Task { await state.sendCodeTerminalInput(sessionKey: sessionKey, projectId: projectId, data: "\u{0C}") }
                    }
                } label: {
                    Image(systemName: "eraser")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                }
                .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                .help(L("Clear (⌘K)"))

                Button {
                    let cursor = state.codeTerminalBox(for: sessionKey).cursor
                    Task {
                        await state.restartCodeTerminalSession(
                            sessionKey: sessionKey,
                            projectId: projectId,
                            threadId: threadId,
                            cols: cursor?.columns ?? 100,
                            rows: cursor?.rows ?? 28
                        )
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                }
                .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                .disabled(projectId.isEmpty)
                .help(L("Restart Terminal session"))

                let isSplit = state.codeTerminalSplitKeyByPrimary[sessionKey] != nil
                Button {
                    guard !projectId.isEmpty, !sessionKey.isEmpty else { return }
                    Task {
                        if isSplit {
                            await state.closeCodeTerminalSplit(primaryKey: sessionKey, projectId: projectId)
                        } else {
                            await state.openCodeTerminalSplit(primaryKey: sessionKey, projectId: projectId, threadId: threadId)
                        }
                    }
                } label: {
                    Image(systemName: isWide ? "rectangle.split.2x1" : "rectangle.split.1x2")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(isSplit ? AnymorphColor.fgPrimary : AnymorphColor.fgSecondary)
                }
                .anymorphButton(size: .inline, appearance: isSplit ? .light : .ghost, iconOnly: true)
                .disabled(projectId.isEmpty)
                .help(isSplit ? L("Close split") : L("Split Terminal"))
                .accessibilityLabel(isSplit ? L("Close split") : L("Split Terminal"))
                .accessibilityAddTraits(isSplit ? .isSelected : [])

                Button {
                    withAnimation(AnymorphMotion.fast) { showTerminalSearch.toggle() }
                    if !showTerminalSearch { terminalSearchQuery = "" }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(showTerminalSearch ? AnymorphColor.fgPrimary : AnymorphColor.fgSecondary)
                }
                .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                .disabled(projectId.isEmpty)
                .help(L("Find in Terminal (⌘F)"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .overlay(alignment: .bottom) { AnymorphDivider() }
    }

}

/// Reads recent terminal blocks for only the bound thread via `CodeThreadBox.messagesRevision` +
/// `unobservedCodeMessages(for:)` while the terminal tab is active, preventing background thread activity from
/// waking parked terminal tabs.
private struct InspectorTerminalAgentLogSection: View {
    let state: MorphAppState
    let threadId: String?
    let isActiveTab: Bool
    @Binding var showAgentLog: Bool

    var body: some View {
        let termBlocks: [CodeTurnBlock] = {
            guard isActiveTab, let tid = threadId else { return [] }
            let box = state.codeThreadBox(for: tid)
            _ = box.messagesRevision
            let msgs = state.unobservedCodeMessages(for: tid)
            guard !msgs.isEmpty else { return [] }
            var found: [CodeTurnBlock] = []
            found.reserveCapacity(6)
            outer: for msg in msgs.reversed() {
                guard let blocks = msg.blocks else { continue }
                for blk in blocks.reversed() where blk.kind == "terminal" {
                    found.append(blk)
                    if found.count == 6 { break outer }
                }
            }
            return found.reversed()
        }()
        if !termBlocks.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(AnymorphMotion.fast) { showAgentLog.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showAgentLog ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(AnymorphColor.fgQuaternary)
                        Text(L("Agent Run History (%@)", termBlocks.count))
                            .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)

                if showAgentLog {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(termBlocks) { blk in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text("$ \(blk.command ?? blk.title ?? "")")
                                            .anymorphText(.caption, weight: .strong, color: AnymorphColor.fgPrimary, monospaced: true)
                                            .lineLimit(2)
                                        Spacer()
                                        if let code = blk.exitCode, code != 0 {
                                            Text(L("exit %@", code))
                                                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary, monospaced: true)
                                        }
                                    }
                                    if let out = blk.stdout, out.hasNonWhitespaceContent {
                                        let tail = out.count > 4_000 ? "…\n" + String(out.suffix(4_000)) : out
                                        Text(tail)
                                            .font(AnymorphFonts.font(.caption, weight: .base, monospaced: true))
                                            .foregroundStyle(AnymorphColor.fgSecondary)
                                            .textSelection(.enabled)
                                    }
                                    if let errOut = blk.stderr, errOut.hasNonWhitespaceContent {
                                        let tail = errOut.count > 4_000 ? "…\n" + String(errOut.suffix(4_000)) : errOut
                                        Text(tail)
                                            .font(AnymorphFonts.font(.caption, weight: .base, monospaced: true))
                                            .foregroundStyle(AnymorphColor.fgTertiary)
                                            .textSelection(.enabled)
                                    }
                                }
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous).fill(AnymorphColor.bgGrouped))
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.bottom, 10)
                    }
                    .frame(maxHeight: 220)
                }
            }
            .overlay(alignment: .top) { AnymorphDivider() }
        }
    }
}

// MARK: - Terminal Area

/// The terminal under the tab bar: an optional search bar and one pane, or two live panes when the tab is split.
/// Observes only its own `CodeTerminalBox` (gated by `isActive`) so background PTY activity never wakes parked tabs.
struct InspectorTerminalArea: View {
    @Bindable var state: MorphAppState
    let primaryKey: String
    let splitKey: String?
    let projectId: String
    let threadId: String?
    let isWide: Bool
    var isActive: Bool = true
    @Binding var isSearchVisible: Bool
    @Binding var query: String
    @Binding var activeIndex: Int
    let onOpenURL: (URL) -> Void
    let onOpenFileLink: (String, Int?) -> Void

    var body: some View {
        let primaryBox = state.codeTerminalBox(for: primaryKey)
        let _ = isActive ? primaryBox.revision : 0
        let matches = isActive && isSearchVisible && !query.isEmpty
            ? state.searchCodeTerminal(sessionKey: primaryKey, query: query)
            : []
        let index = matches.isEmpty ? 0 : min(max(activeIndex, 0), matches.count - 1)
        VStack(spacing: 0) {
            if isSearchVisible {
                searchBar(matchCount: matches.count, index: index)
            }
            if let splitKey {
                let layout = isWide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                layout {
                    pane(sessionKey: primaryKey, matches: matches, activeIndex: index)
                    Rectangle()
                        .fill(AnymorphColor.strokeLight)
                        .frame(width: isWide ? 1 : nil, height: isWide ? nil : 1)
                    pane(sessionKey: splitKey, matches: [], activeIndex: 0)
                        .task(id: "\(isActive)|\(splitKey)") {
                            guard isActive else { return }
                            await state.ensureCodeTerminalSession(sessionKey: splitKey, projectId: projectId, threadId: threadId, cols: 80, rows: 24)
                        }
                }
            } else {
                pane(sessionKey: primaryKey, matches: matches, activeIndex: index)
            }
        }
        .onChange(of: query) { _, _ in
            // A new query starts at the newest match, at the bottom.
            activeIndex = Int.max
        }
    }

    private func pane(sessionKey: String, matches: [TerminalSearchMatch], activeIndex: Int) -> some View {
        let box = state.codeTerminalBox(for: sessionKey)
        let _ = isActive ? box.revision : 0
        return MorphTerminalView(
            state: state,
            sessionKey: sessionKey,
            projectId: projectId,
            searchMatches: matches,
            activeSearchMatchIndex: activeIndex,
            links: isActive ? state.detectCodeTerminalLinks(sessionKey: sessionKey) : [],
            mouseTrackingMode: box.mouseMode,
            sgrMouseMode: box.sgrMouse,
            onOpenURL: onOpenURL,
            onOpenFileLink: onOpenFileLink,
            onFindShortcut: { isSearchVisible = true }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func searchBar(matchCount: Int, index: Int) -> some View {
        HStack(spacing: 6) {
            AnymorphTextField(L("Find in Terminal"), text: $query, leadingSystemImage: "magnifyingglass", appearance: .filled, focusOnAppear: true) {
                step(1, count: matchCount, from: index)
            }
            .onKeyPress(.escape) {
                close()
                return .handled
            }
            Text(matchCount == 0 ? (query.isEmpty ? "" : "0/0") : "\(index + 1)/\(matchCount)")
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true, monospaced: true)
                .frame(minWidth: 36, alignment: .trailing)
            Button {
                step(-1, count: matchCount, from: index)
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgSecondary)
            }
            .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
            .disabled(matchCount == 0)
            .help(L("Previous match"))
            Button {
                step(1, count: matchCount, from: index)
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgSecondary)
            }
            .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
            .disabled(matchCount == 0)
            .help(L("Next match"))
            Button {
                close()
            } label: {
                MorphLucideIcon(.x, size: 11)
            }
            .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
            .help(L("Close search (Esc)"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .overlay(alignment: .bottom) { AnymorphDivider() }
    }

    private func step(_ delta: Int, count: Int, from index: Int) {
        guard count > 0 else { return }
        activeIndex = (index + delta + count) % count
    }

    private func close() {
        isSearchVisible = false
        query = ""
    }
}

// MARK: - Checkbox

/// Small ink checkbox in Morph's one-tone style (no system accent color).
struct InspectorCheckbox: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: AnymorphRadius.xs, style: .continuous)
                    .fill(isOn ? AnymorphColor.bgInverse : Color.clear)
                    .overlay(
                        RoundedRectangle(cornerRadius: AnymorphRadius.xs, style: .continuous)
                            .strokeBorder(isOn ? AnymorphColor.bgInverse : AnymorphColor.strokeStrongHairline, lineWidth: 1)
                    )
                    .overlay {
                        if isOn {
                            Image(systemName: "checkmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(AnymorphColor.fgInverse)
                        }
                    }
                    .frame(width: 14, height: 14)
                Text(title)
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.morphPlain)
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? L("On") : L("Off"))
    }
}

// MARK: - CI Checks

/// Logs live only while the row is open. Reopening or refreshing the PR starts a new request.
/// Renders lines in a `LazyVStack` (bounded to the trailing 2,000 lines) so multi-megabyte CI logs never freeze layout.
private struct InspectorCheckLog: View {
    let state: MorphAppState
    let scope: CodeGitHistoryScope
    let number: Int
    let check: CodeGitCheckRun
    @State private var response: CodeGitCILogResponse?
    @State private var logLines: [String] = []
    @State private var loading = true

    var body: some View {
        Group {
            if let response, check.matchesLog(response) {
                ScrollView {
                    if logLines.isEmpty {
                        Text(L("Log is empty."))
                            .font(AnymorphFonts.font(.caption, weight: .base, monospaced: true))
                            .foregroundStyle(AnymorphColor.fgSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(Array(logLines.enumerated()), id: \.offset) { _, line in
                                Text(line.isEmpty ? " " : line)
                                    .font(AnymorphFonts.font(.caption, weight: .base, monospaced: true))
                                    .foregroundStyle(AnymorphColor.fgSecondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .textSelection(.enabled)
                        .padding(8)
                    }
                }
                .defaultScrollAnchor(.bottom)
                .frame(maxHeight: 220)
                .background(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous).fill(AnymorphColor.bgGrouped))
            } else if loading {
                HStack(spacing: 6) {
                    MorphAntigravityDots(dotSize: 2.0, spacing: 2.0)
                    Text(L("Loading CI log…"))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                }
            } else {
                Text(L("Failed to load CI log."))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
            }
        }
        .task(id: check) {
            loading = true
            response = nil
            logLines = []
            let result = await state.fetchCodeGitPRCILogs(projectId: scope.projectId, threadId: scope.threadId, number: number, check: check.name)
            guard !Task.isCancelled else { return }
            if let result, check.matchesLog(result) {
                let raw = result.log
                let parsedLines = await Task.detached(priority: .userInitiated) { () -> [String] in
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return [] }
                    let all = trimmed.split(separator: "\n", omittingEmptySubsequences: false)
                    let tail = all.count > 2_000 ? all.suffix(2_000) : all[...]
                    return tail.map(String.init)
                }.value
                guard !Task.isCancelled else { return }
                logLines = parsedLines
            }
            response = result
            loading = false
        }
    }
}
struct InspectorCheckSummary {
    let passed: Int
    let failed: Int
    let running: Int

    init(checks: [CodeGitCheckRun]) {
        var p = 0, f = 0, r = 0
        for check in checks {
            switch Self.outcome(check) {
            case .passed: p += 1
            case .failed: f += 1
            case .running: r += 1
            }
        }
        passed = p
        failed = f
        running = r
    }

    var label: String {
        var parts: [String] = []
        if passed > 0 { parts.append(L("%@ passed", passed)) }
        if failed > 0 { parts.append(L("%@ failed__v2", failed)) }
        if running > 0 { parts.append(L("%@ running", running)) }
        return parts.isEmpty ? L("No checks") : parts.joined(separator: " · ")
    }

    /// The checks as one state: failed when any failed, running while any runs, passed otherwise.
    var overall: Outcome {
        if failed > 0 { return .failed }
        if running > 0 { return .running }
        return .passed
    }

    enum Outcome { case passed, failed, running }

    static func outcome(_ check: CodeGitCheckRun) -> Outcome {
        let conclusion = check.conclusion.lowercased()
        let status = check.status.lowercased()
        switch conclusion {
        case "success", "neutral", "skipped": return .passed
        case "failure", "cancelled", "timed_out", "action_required", "startup_failure", "stale": return .failed
        default: break
        }
        if status == "completed" && conclusion.isEmpty { return .passed }
        return .running
    }

    static func label(for check: CodeGitCheckRun) -> String {
        switch outcome(check) {
        case .passed: return check.conclusion.lowercased() == "skipped" ? L("Skipped") : L("Passed")
        case .failed: return L("Failed")
        case .running: return check.status.lowercased() == "queued" ? L("Queued") : L("In Progress")
        }
    }
}

/// A check's state as a mark in ink, since Morph tells states apart by mark and word: a quiet check when it
/// passed, a filled cross when it failed and a dotted ring while it runs.
struct InspectorCheckMark: View {
    let outcome: InspectorCheckSummary.Outcome

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(color)
            .accessibilityHidden(true)
    }

    private var symbol: String {
        switch outcome {
        case .passed: return "checkmark.circle"
        case .failed: return "xmark.circle.fill"
        case .running: return "circle.dotted"
        }
    }

    private var color: Color {
        switch outcome {
        case .passed: return AnymorphColor.fgTertiary
        case .failed: return AnymorphColor.fgPrimary
        case .running: return AnymorphColor.fgQuaternary
        }
    }
}

// MARK: - Diff Model & Parser

struct InspectorDiffHunk: Identifiable, Equatable, Sendable {
    let index: Int
    let header: String
    let oldStart: Int
    let newStart: Int
    /// Hunk body lines, each starting with " ", "+", "-" or "\".
    let body: [String]

    var id: Int { index }
    var patchText: String { ([header] + body).joined(separator: "\n") }

    init(index: Int, header: String, oldStart: Int, newStart: Int, body: [String]) {
        self.index = index
        self.header = header
        self.oldStart = oldStart
        self.newStart = newStart
        self.body = body
    }

    init(gitHunk: CodeGitDiffHunk) {
        let lines = gitHunk.lines.first?.hasPrefix("@@") == true ? Array(gitHunk.lines.dropFirst()) : gitHunk.lines
        self.init(index: gitHunk.index, header: gitHunk.header, oldStart: gitHunk.oldStart, newStart: gitHunk.newStart, body: lines)
    }
}

struct InspectorDiffRow: Identifiable, Equatable, Sendable {
    enum Kind: Sendable { case context, add, remove, meta }

    let id: Int
    let kind: Kind
    let text: String
    let oldLine: Int?
    let newLine: Int?

    var marker: String {
        switch kind {
        case .add: return "+"
        case .remove: return "−"
        case .context, .meta: return " "
        }
    }

    var rawLine: String {
        switch kind {
        case .add: return "+" + text
        case .remove: return "-" + text
        case .context: return " " + text
        case .meta: return text
        }
    }

    var lineLabel: String? { (newLine ?? oldLine).map(String.init) }
}

struct InspectorSplitRow: Identifiable {
    let id: Int
    let left: InspectorDiffRow?
    let right: InspectorDiffRow?

    var anchor: InspectorDiffRow? { right ?? left }
}

enum InspectorDiffParser {
    static func rows(for hunk: InspectorDiffHunk) -> [InspectorDiffRow] {
        var out: [InspectorDiffRow] = []
        out.reserveCapacity(hunk.body.count)
        var old = hunk.oldStart
        var new = hunk.newStart
        for (index, line) in hunk.body.enumerated() {
            let first = line.first
            let rest = String(line.dropFirst())
            switch first {
            case "+":
                out.append(InspectorDiffRow(id: index, kind: .add, text: rest, oldLine: nil, newLine: new))
                new += 1
            case "-":
                out.append(InspectorDiffRow(id: index, kind: .remove, text: rest, oldLine: old, newLine: nil))
                old += 1
            case "\\":
                out.append(InspectorDiffRow(id: index, kind: .meta, text: line, oldLine: nil, newLine: nil))
            default:
                out.append(InspectorDiffRow(id: index, kind: .context, text: rest, oldLine: old, newLine: new))
                old += 1
                new += 1
            }
        }
        return out
    }

    /// Pairs removed and added runs side by side; context lines appear on both sides.
    static func splitRows(_ rows: [InspectorDiffRow]) -> [InspectorSplitRow] {
        var out: [InspectorSplitRow] = []
        var removed: [InspectorDiffRow] = []
        var added: [InspectorDiffRow] = []
        var nextId = 0

        func flush() {
            let count = max(removed.count, added.count)
            for i in 0..<count {
                out.append(InspectorSplitRow(
                    id: nextId,
                    left: i < removed.count ? removed[i] : nil,
                    right: i < added.count ? added[i] : nil
                ))
                nextId += 1
            }
            removed.removeAll()
            added.removeAll()
        }

        for row in rows {
            switch row.kind {
            case .remove:
                if !added.isEmpty { flush() }
                removed.append(row)
            case .add:
                added.append(row)
            case .context, .meta:
                flush()
                out.append(InspectorSplitRow(id: nextId, left: row, right: row))
                nextId += 1
            }
        }
        flush()
        return out
    }

    static func gutterWidth(for rows: [InspectorDiffRow]) -> CGFloat {
        let maxLine = rows.reduce(0) { max($0, $1.oldLine ?? 0, $1.newLine ?? 0) }
        let digits = max(2, String(maxLine).count)
        return CGFloat(digits) * 7 + 8
    }

    /// Splits a unified `git diff` into hunks per file path.
    static func parseFiles(diff: String) -> [String: [InspectorDiffHunk]] {
        guard !diff.isEmpty else { return [:] }
        var result: [String: [InspectorDiffHunk]] = [:]
        var currentPath: String?
        var hunks: [InspectorDiffHunk] = []
        var header: String?
        var oldStart = 0
        var newStart = 0
        var body: [String] = []

        func flushHunk() {
            if let h = header {
                hunks.append(InspectorDiffHunk(index: hunks.count, header: h, oldStart: oldStart, newStart: newStart, body: body))
            }
            header = nil
            body = []
        }
        func flushFile() {
            flushHunk()
            if let path = currentPath, !hunks.isEmpty {
                result[path, default: []] += hunks
            }
            hunks = []
        }

        for sub in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(sub)
            if line.hasPrefix("diff --git ") {
                flushFile()
                if let range = line.range(of: " b/", options: .backwards) {
                    currentPath = String(line[range.upperBound...])
                } else {
                    currentPath = nil
                }
                continue
            }
            if header != nil, let first = line.first, first == " " || first == "+" || first == "-" || first == "\\" {
                body.append(line)
                continue
            }
            if line.hasPrefix("@@") {
                flushHunk()
                let parsed = parseHunkHeader(line)
                header = line
                oldStart = parsed.old
                newStart = parsed.new
                continue
            }
            if line.hasPrefix("+++ ") {
                let p = String(line.dropFirst(4))
                if p != "/dev/null" {
                    currentPath = p.hasPrefix("b/") ? String(p.dropFirst(2)) : p
                }
            }
        }
        flushFile()
        return result
    }

    static func parseHunkHeader(_ line: String) -> (old: Int, new: Int) {
        let parts = line.split(separator: " ")
        func start(_ token: Substring?) -> Int {
            guard let token else { return 1 }
            let numbers = token.dropFirst().split(separator: ",")
            return numbers.first.flatMap { Int($0) } ?? 1
        }
        let oldToken = parts.first(where: { $0.hasPrefix("-") })
        let newToken = parts.first(where: { $0.hasPrefix("+") })
        return (start(oldToken), start(newToken))
    }
}

// MARK: - Hunk View (syntax-highlighted unified / side-by-side diff with inline review)

struct InspectorHunkAction: Identifiable, Sendable {
    let id: String
    let title: String
    let isProminent: Bool
    let perform: @MainActor () -> Void
}

/// Off-`@Observable` per-directory sort memo & 15s freshness tracker for the Files inspector tree.
@MainActor
private final class InspectorTreeDirectoryCache {
    private struct SortEntry {
        let count: Int
        let digest: UInt64
        let sorted: [CodeWorkspaceTreeEntry]
    }

    private var sortedByKey: [String: SortEntry] = [:]
    private var loadedAtByKey: [String: Date] = [:]

    func markLoaded(_ key: String) {
        loadedAtByKey[key] = Date()
    }

    func isFresh(_ key: String, ttl: TimeInterval) -> Bool {
        guard let loadedAt = loadedAtByKey[key] else { return false }
        return Date().timeIntervalSince(loadedAt) < ttl
    }

    func sortedEntries(for key: String, entries: [CodeWorkspaceTreeEntry]) -> [CodeWorkspaceTreeEntry] {
        var digest = MorphCatalogSearch.fnv1a64OffsetBasis
        for entry in entries {
            digest = MorphCatalogSearch.fnv1a64(entry.path, seed: digest)
            digest = MorphCatalogSearch.fnv1a64Combine(digest, value: entry.isDir ? 1 : 0)
            digest = MorphCatalogSearch.fnv1a64Combine(digest, value: UInt64(bitPattern: Int64(entry.sizeBytes ?? -1)))
        }
        if let hit = sortedByKey[key], hit.count == entries.count, hit.digest == digest {
            return hit.sorted
        }
        let sorted = entries.sorted { lhs, rhs in
            if lhs.isDir != rhs.isDir { return lhs.isDir }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        sortedByKey[key] = SortEntry(count: entries.count, digest: digest, sorted: sorted)
        return sorted
    }
}

/// Bounded MainActor cache for parsed branch & commit unified diffs so revisiting a branch or commit skips re-parsing.
@MainActor
private final class InspectorParsedDiffCache {
    static let shared = InspectorParsedDiffCache()

    private struct Key: Hashable {
        let scope: String
        let utf8Count: Int
        let digest: UInt64
    }

    private struct Entry {
        let value: [String: [InspectorDiffHunk]]
        var lastUsed: UInt64
    }

    private var entries: [Key: Entry] = [:]
    private var tick: UInt64 = 0
    private let maxEntries = 32

    private func makeKey(scope: String, diff: String) -> Key {
        Key(scope: scope, utf8Count: diff.utf8.count, digest: MorphCatalogSearch.fnv1a64(diff))
    }

    func get(scope: String, diff: String) -> [String: [InspectorDiffHunk]]? {
        let key = makeKey(scope: scope, diff: diff)
        guard var hit = entries[key] else { return nil }
        tick &+= 1
        hit.lastUsed = tick
        entries[key] = hit
        return hit.value
    }

    func set(_ parsed: [String: [InspectorDiffHunk]], scope: String, diff: String) {
        let key = makeKey(scope: scope, diff: diff)
        tick &+= 1
        if entries.count >= maxEntries {
            let removeCount = max(1, maxEntries / 4)
            let oldest = entries.sorted { $0.value.lastUsed < $1.value.lastUsed }.prefix(removeCount)
            for (k, _) in oldest {
                entries.removeValue(forKey: k)
            }
        }
        entries[key] = Entry(value: parsed, lastUsed: tick)
    }
}

/// Bounded MainActor cache for parsed diff rows, split pairs, and syntax-highlighted lines in `InspectorHunkView`
/// keyed without string-join allocations. Hunks <= 80 lines highlight synchronously; hunks 81...500 lines render
/// plain immediately and upgrade asynchronously off `@MainActor`.
@MainActor
private final class InspectorHunkRenderCache {
    static let shared = InspectorHunkRenderCache()

    static let syncHighlightLineThreshold = 80
    static let maxSyntaxHighlightLines = 500

    struct CacheKey: Hashable, Sendable {
        let filePath: String
        let hunkId: Int
        let bodyCount: Int
        let bodyDigest: UInt64
        let language: String
        let isDark: Bool
    }

    struct CachedHunk {
        let key: CacheKey
        let rows: [InspectorDiffRow]
        let splitRows: [InspectorSplitRow]
        let gutter: CGFloat
        let attributedByRowId: [Int: AttributedString]
        let isSyntaxHighlighted: Bool
        let needsAsyncHighlight: Bool
    }

    private struct Entry {
        var value: CachedHunk
        var lastUsed: UInt64
    }

    private var entries: [CacheKey: Entry] = [:]
    private var tick: UInt64 = 0
    private let maxEntries = 128

    nonisolated static func buildHighlightedRows(
        rows: [InspectorDiffRow],
        language: String,
        fontSize: CGFloat
    ) -> [Int: AttributedString] {
        var attributedByRowId: [Int: AttributedString] = [:]
        attributedByRowId.reserveCapacity(rows.count)
        for row in rows where row.kind != .meta && !row.text.isEmpty {
            let tokens = MorphSyntaxHighlighter.tokenize(row.text, language: language).first ?? [SyntaxToken(text: row.text, kind: .plain)]
            attributedByRowId[row.id] = MorphSyntaxPalette.attributedLine(tokens, fontSize: fontSize)
        }
        return attributedByRowId
    }

    func storeHighlighted(_ attributedByRowId: [Int: AttributedString], for key: CacheKey) {
        guard var hit = entries[key] else { return }
        tick &+= 1
        hit.lastUsed = tick
        hit.value = CachedHunk(
            key: key,
            rows: hit.value.rows,
            splitRows: hit.value.splitRows,
            gutter: hit.value.gutter,
            attributedByRowId: attributedByRowId,
            isSyntaxHighlighted: true,
            needsAsyncHighlight: false
        )
        entries[key] = hit
    }

    func cached(
        for hunk: InspectorDiffHunk,
        filePath: String,
        language: String,
        fontSize: CGFloat,
        isDark: Bool
    ) -> CachedHunk {
        var digest = MorphCatalogSearch.fnv1a64(hunk.header)
        digest = MorphCatalogSearch.fnv1a64Combine(digest, value: UInt64(bitPattern: Int64(hunk.oldStart)))
        digest = MorphCatalogSearch.fnv1a64Combine(digest, value: UInt64(bitPattern: Int64(hunk.newStart)))
        for line in hunk.body {
            digest = MorphCatalogSearch.fnv1a64(line, seed: digest)
            digest = MorphCatalogSearch.fnv1a64Combine(digest, value: 0x0A)
        }
        let key = CacheKey(
            filePath: filePath,
            hunkId: hunk.id,
            bodyCount: hunk.body.count,
            bodyDigest: digest,
            language: language,
            isDark: isDark
        )
        tick &+= 1
        if var hit = entries[key] {
            hit.lastUsed = tick
            entries[key] = hit
            return hit.value
        }

        let rows = InspectorDiffParser.rows(for: hunk)
        let splitRows = InspectorDiffParser.splitRows(rows)
        let gutter = InspectorDiffParser.gutterWidth(for: rows)
        let shouldHighlightSync = rows.count <= Self.syncHighlightLineThreshold
        let needsAsyncHighlight = !shouldHighlightSync && rows.count <= Self.maxSyntaxHighlightLines
        let attributedByRowId: [Int: AttributedString] = shouldHighlightSync
            ? Self.buildHighlightedRows(rows: rows, language: language, fontSize: fontSize)
            : [:]

        let value = CachedHunk(
            key: key,
            rows: rows,
            splitRows: splitRows,
            gutter: gutter,
            attributedByRowId: attributedByRowId,
            isSyntaxHighlighted: shouldHighlightSync,
            needsAsyncHighlight: needsAsyncHighlight
        )
        if entries.count >= maxEntries {
            let removeCount = max(1, maxEntries / 4)
            let oldest = entries.sorted { $0.value.lastUsed < $1.value.lastUsed }.prefix(removeCount)
            for (k, _) in oldest {
                entries.removeValue(forKey: k)
            }
        }
        entries[key] = Entry(value: value, lastUsed: tick)
        return value
    }
}

private struct InspectorRowYBounds: Equatable {
    let minY: CGFloat
    let maxY: CGFloat
}

@MainActor
@Observable
private final class InspectorHunkHoverState {
    var hoveredRowId: Int? = nil
    var hoveredMinY: CGFloat = 0
}

/// Off-`@Observable` per-hunk row geometry index paired with a single `.onContinuousHover` tracking area,
/// replacing up to 500 per-line `.onHover` tracking areas per hunk with one tracking area and zero row redraws.
@MainActor
private final class InspectorHunkHoverTracker {
    let state = InspectorHunkHoverState()
    private var boundsByRowId: [Int: InspectorRowYBounds] = [:]

    func setBounds(_ bounds: InspectorRowYBounds, for rowId: Int) {
        boundsByRowId[rowId] = bounds
    }

    func removeBounds(for rowId: Int) {
        boundsByRowId.removeValue(forKey: rowId)
        if state.hoveredRowId == rowId {
            state.hoveredRowId = nil
        }
    }

    func updateHover(y: CGFloat?) {
        guard let y else {
            if state.hoveredRowId != nil {
                state.hoveredRowId = nil
            }
            return
        }
        for (rowId, bounds) in boundsByRowId {
            if y >= bounds.minY && y <= bounds.maxY {
                if state.hoveredRowId != rowId {
                    state.hoveredRowId = rowId
                }
                if abs(state.hoveredMinY - bounds.minY) > 0.5 {
                    state.hoveredMinY = bounds.minY
                }
                return
            }
        }
        if state.hoveredRowId != nil {
            state.hoveredRowId = nil
        }
    }
}

private struct InspectorHunkFloatingReviewButton: View {
    let hoverState: InspectorHunkHoverState
    let reviewAnchor: Int?
    let onRequestReview: (Int) -> Void

    var body: some View {
        if let rowId = hoverState.hoveredRowId, reviewAnchor != rowId {
            Button {
                onRequestReview(rowId)
            } label: {
                Image(systemName: "text.bubble")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .frame(width: 20, height: 16)
                    .background(
                        RoundedRectangle(cornerRadius: AnymorphRadius.xs, style: .continuous)
                            .fill(AnymorphColor.bgCard)
                            .overlay(RoundedRectangle(cornerRadius: AnymorphRadius.xs, style: .continuous).strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
                    )
            }
            .buttonStyle(.morphPlain)
            .padding(.trailing, 4)
            .offset(y: hoverState.hoveredMinY)
            .help(L("Request Change on This Line"))
        }
    }
}

struct InspectorHunkView: View, Equatable {
    let hunk: InspectorDiffHunk
    let path: String
    let language: String
    let layout: InspectorDiffLayout
    let actions: [InspectorHunkAction]
    var allowsReview = true
    let onReview: (_ lineRange: String?, _ snippet: String, _ instruction: String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    /// -1 for the whole hunk, otherwise the row id the review box opens under.
    @State private var reviewAnchor: Int?
    @State private var asyncHighlightedKey: InspectorHunkRenderCache.CacheKey?
    @State private var asyncHighlightedRows: [Int: AttributedString] = [:]
    @State private var hoverTracker = InspectorHunkHoverTracker()

    private static let codeFontSize: CGFloat = 11.5
    private static let hunkAnchor = -1

    private var hunkCoordinateSpace: String {
        "inspector-hunk-\(path)-\(hunk.id)"
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.hunk == rhs.hunk,
              lhs.path == rhs.path,
              lhs.language == rhs.language,
              lhs.layout == rhs.layout,
              lhs.allowsReview == rhs.allowsReview,
              lhs.actions.count == rhs.actions.count else {
            return false
        }
        for (a, b) in zip(lhs.actions, rhs.actions) {
            if a.id != b.id || a.title != b.title || a.isProminent != b.isProminent {
                return false
            }
        }
        return true
    }

    var body: some View {
        let cached = InspectorHunkRenderCache.shared.cached(
            for: hunk,
            filePath: path,
            language: language,
            fontSize: Self.codeFontSize,
            isDark: colorScheme == .dark
        )
        let hasAsyncHighlight = asyncHighlightedKey == cached.key
        let effectiveAttributed = cached.isSyntaxHighlighted
            ? cached.attributedByRowId
            : (hasAsyncHighlight ? asyncHighlightedRows : cached.attributedByRowId)
        let rows = cached.rows
        let gutter = cached.gutter
        let coordSpace = hunkCoordinateSpace
        VStack(alignment: .leading, spacing: 0) {
            header
            if reviewAnchor == Self.hunkAnchor {
                reviewBox(lineRange: hunkRange(rows), snippet: hunk.patchText)
            }
            Group {
                if layout == .split {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(cached.splitRows) { pair in
                            splitRow(pair, gutter: gutter, attributed: effectiveAttributed, coordSpace: coordSpace)
                            if let anchor = pair.anchor, reviewAnchor == anchor.id {
                                reviewBox(lineRange: anchor.lineLabel, snippet: [pair.left?.rawLine, pair.right?.rawLine].compactMap { $0 }.uniqued().joined(separator: "\n"))
                            }
                        }
                    }
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in
                            unifiedRow(row, gutter: gutter, attributed: effectiveAttributed, coordSpace: coordSpace)
                            if reviewAnchor == row.id {
                                reviewBox(lineRange: row.lineLabel, snippet: row.rawLine)
                            }
                        }
                    }
                }
            }
            .coordinateSpace(name: coordSpace)
            .overlay(alignment: .topTrailing) {
                if allowsReview {
                    InspectorHunkFloatingReviewButton(
                        hoverState: hoverTracker.state,
                        reviewAnchor: reviewAnchor,
                        onRequestReview: openReview
                    )
                }
            }
            .onContinuousHover(coordinateSpace: .named(coordSpace)) { phase in
                guard allowsReview else { return }
                switch phase {
                case .active(let location):
                    hoverTracker.updateHover(y: location.y)
                case .ended:
                    hoverTracker.updateHover(y: nil)
                }
            }
        }
        .task(id: cached.needsAsyncHighlight && !hasAsyncHighlight ? cached.key : nil) {
            guard cached.needsAsyncHighlight, asyncHighlightedKey != cached.key else { return }
            let rowsToHighlight = cached.rows
            let lang = language
            let fontSize = Self.codeFontSize
            let targetKey = cached.key
            let built = await Task.detached(priority: .userInitiated) {
                InspectorHunkRenderCache.buildHighlightedRows(rows: rowsToHighlight, language: lang, fontSize: fontSize)
            }.value
            guard !Task.isCancelled else { return }
            InspectorHunkRenderCache.shared.storeHighlighted(built, for: targetKey)
            asyncHighlightedRows = built
            asyncHighlightedKey = targetKey
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text(hunk.header)
                .anymorphText(.caption, weight: .emphasis, color: MorphSyntaxPalette.diffHeaderFg, monospaced: true)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if allowsReview {
                Button {
                    openReview(Self.hunkAnchor)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "text.bubble")
                            .font(.system(size: 10, weight: .medium))
                        Text(L("Request changes"))
                            .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                    }
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .help(L("Add a change request for this hunk to the composer"))
            }
            ForEach(actions) { action in
                Button(action.title, action: action.perform)
                    .buttonStyle(.morphPlain)
                    .anymorphText(.caption, weight: .emphasis, color: action.isProminent ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(MorphSyntaxPalette.diffHeaderBg)
    }

    private func lineNumber(_ value: Int?, width: CGFloat) -> some View {
        Text(value.map(String.init) ?? "")
            .font(.system(size: Self.codeFontSize, design: .monospaced))
            .foregroundStyle(AnymorphColor.fgQuaternary)
            .frame(width: width, alignment: .trailing)
            .padding(.trailing, 4)
    }

    private func code(_ row: InspectorDiffRow, attributed: [Int: AttributedString]) -> Text {
        if row.kind == .meta {
            return Text(row.text)
                .font(.system(size: Self.codeFontSize, design: .monospaced).italic())
                .foregroundStyle(AnymorphColor.fgTertiary)
        }
        if row.text.isEmpty {
            return Text(" ").font(.system(size: Self.codeFontSize, design: .monospaced))
        }
        if let cached = attributed[row.id] {
            return Text(cached)
        }
        return Text(row.text)
            .font(.system(size: Self.codeFontSize, design: .monospaced))
            .foregroundStyle(AnymorphColor.fgPrimary)
    }

    private static func background(_ kind: InspectorDiffRow.Kind) -> Color {
        switch kind {
        case .add: return MorphSyntaxPalette.diffAddBg
        case .remove: return MorphSyntaxPalette.diffRemoveBg
        case .context, .meta: return Color.clear
        }
    }

    private static func markerColor(_ kind: InspectorDiffRow.Kind) -> Color {
        switch kind {
        case .add: return MorphSyntaxPalette.diffAddFg
        case .remove: return MorphSyntaxPalette.diffRemoveFg
        case .context, .meta: return AnymorphColor.fgQuaternary
        }
    }

    private func unifiedRow(_ row: InspectorDiffRow, gutter: CGFloat, attributed: [Int: AttributedString], coordSpace: String) -> some View {
        let trackHover = allowsReview && row.kind != .meta
        return HStack(alignment: .firstTextBaseline, spacing: 0) {
            lineNumber(row.oldLine, width: gutter)
            lineNumber(row.newLine, width: gutter)
            Text(row.marker)
                .font(.system(size: Self.codeFontSize, weight: .semibold, design: .monospaced))
                .foregroundStyle(Self.markerColor(row.kind))
                .frame(width: 14, alignment: .center)
            code(row, attributed: attributed)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 1)
        .padding(.trailing, 6)
        .background(Self.background(row.kind))
        .modifier(InspectorHunkRowBoundsTracker(
            enabled: trackHover,
            rowId: row.id,
            coordSpace: coordSpace,
            tracker: hoverTracker
        ))
        .contextMenu {
            if row.kind != .meta {
                if allowsReview {
                    Button(L("Request Change on This Line")) { openReview(row.id) }
                }
            }
        }
    }

    private func splitHalf(_ row: InspectorDiffRow?, isOld: Bool, gutter: CGFloat, attributed: [Int: AttributedString]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            if let row {
                lineNumber(isOld ? row.oldLine : row.newLine, width: gutter)
                code(row, attributed: attributed)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Color.clear.frame(width: gutter + 4, height: 1)
                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, 1)
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(row.map { Self.background($0.kind) } ?? AnymorphColor.bgSubtle)
    }

    private func splitRow(_ pair: InspectorSplitRow, gutter: CGFloat, attributed: [Int: AttributedString], coordSpace: String) -> some View {
        let anchor = pair.anchor
        let trackHover = allowsReview && anchor != nil && anchor?.kind != .meta
        return HStack(alignment: .top, spacing: 0) {
            splitHalf(pair.left, isOld: true, gutter: gutter, attributed: attributed)
            Rectangle().fill(AnymorphColor.strokeLight).frame(width: 1)
            splitHalf(pair.right, isOld: false, gutter: gutter, attributed: attributed)
        }
        .fixedSize(horizontal: false, vertical: true)
        .modifier(InspectorHunkRowBoundsTracker(
            enabled: trackHover,
            rowId: anchor?.id ?? -1,
            coordSpace: coordSpace,
            tracker: hoverTracker
        ))
        .contextMenu {
            if let anchor = pair.anchor, anchor.kind != .meta {
                if allowsReview {
                    Button(L("Request Change on This Line")) { openReview(anchor.id) }
                }
            }
        }
    }

    private func reviewBox(lineRange: String?, snippet: String) -> some View {
        InspectorHunkReviewBox(
            fileName: URL(fileURLWithPath: path).lastPathComponent,
            lineRange: lineRange,
            onSubmit: { instruction in
                onReview(lineRange, snippet, instruction)
                reviewAnchor = nil
            },
            onCancel: {
                reviewAnchor = nil
            }
        )
    }

    private func openReview(_ anchor: Int) {
        withAnimation(AnymorphMotion.fast) {
            reviewAnchor = anchor
        }
    }

    private func hunkRange(_ rows: [InspectorDiffRow]) -> String? {
        let lines = rows.compactMap(\.newLine)
        let source = lines.isEmpty ? rows.compactMap(\.oldLine) : lines
        guard let lo = source.min(), let hi = source.max() else { return nil }
        return lo == hi ? "\(lo)" : "\(lo)-\(hi)"
    }
}

/// Reports a realized diff row's local Y bounds within its hunk coordinate space to `InspectorHunkHoverTracker`
/// without creating per-row `.onHover` tracking areas.
private struct InspectorHunkRowBoundsTracker: ViewModifier {
    let enabled: Bool
    let rowId: Int
    let coordSpace: String
    let tracker: InspectorHunkHoverTracker

    func body(content: Content) -> some View {
        if enabled && rowId >= 0 {
            content
                .onGeometryChange(for: InspectorRowYBounds.self) { proxy in
                    let frame = proxy.frame(in: .named(coordSpace))
                    return InspectorRowYBounds(minY: frame.minY, maxY: frame.maxY)
                } action: { bounds in
                    tracker.setBounds(bounds, for: rowId)
                }
                .onDisappear {
                    tracker.removeBounds(for: rowId)
                }
        } else {
            content
        }
    }
}

/// Isolates the hunk change-request text field so typing never re-evaluates `InspectorHunkView.body`.
private struct InspectorHunkReviewBox: View {
    let fileName: String
    let lineRange: String?
    let onSubmit: (String) -> Void
    let onCancel: () -> Void
    @State private var draft = ""

    var body: some View {
        let canAdd = draft.hasNonWhitespaceContent
        VStack(alignment: .leading, spacing: 6) {
            Text(lineRange.map { L("Request Change: %1$@:%2$@", fileName, $0) } ?? L("Request Change: %@", fileName))
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary, monospaced: true)
            HStack(spacing: 6) {
                AnymorphTextField(L("Describe the change to request…"), text: $draft, appearance: .outlined, focusOnAppear: true) {
                    submit()
                }
                Button(L("Add"), action: submit)
                    .morphPill(.primary)
                    .disabled(!canAdd)
                Button(action: onCancel) {
                    MorphLucideIcon(.x, size: 11)
                }
                .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                .help(L("Cancel"))
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AnymorphColor.bgSubtle)
    }

    private func submit() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onSubmit(trimmed)
        draft = ""
    }
}

private extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

/// Branches to pick in the inspector, under a header, with a check on the one in use. A system menu sizes to the
/// longest name and scrolls a long list.
private struct InspectorBranchMenuItems: View {
    let title: String
    let branches: [String]
    let selected: String
    let onSelect: (String) -> Void

    var body: some View {
        Section(title) {
            ForEach(branches, id: \.self) { branch in
                Toggle(branch, isOn: Binding(
                    get: { branch == selected },
                    set: { isOn in
                        if isOn, branch != selected { onSelect(branch) }
                    }
                ))
            }
        }
    }
}

#if DEBUG
/// QA screenshots only: opens the terminal's search bar with a query.
@MainActor
@Observable
final class MorphInspectorQA {
    static let shared = MorphInspectorQA()
    var terminalSearch: String?
    /// Opens the worktree panel under the branch bar, which its Worktree button opens for the member.
    var showsWorktreePanel = false
}
#endif
