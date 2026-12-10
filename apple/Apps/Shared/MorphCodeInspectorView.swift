import SwiftUI
import MorphCore
#if os(macOS)
import AppKit
#endif

public enum CodeInspectorSection: String, CaseIterable, Identifiable, Hashable, Sendable {
    case changes
    case artifacts
    case terminal
    case preview
    case sideChat

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .changes: return L("Changes")
        case .artifacts: return L("Files")
        case .terminal: return L("Terminal")
        case .preview: return L("Preview")
        case .sideChat: return L("Side Chat")
        }
    }
}

/// Which changes the `변경사항` tab lists: the working tree, the branch against its base branch, or recent commits.
enum InspectorDiffScope: String, CaseIterable, Identifiable, Hashable {
    case workingTree
    case branch
    case commits

    var id: String { rawValue }
    var title: String {
        switch self {
        case .workingTree: return L("Working Tree")
        case .branch: return L("Branch Diff")
        case .commits: return L("Commits")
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

/// Right-hand inspector pane (macOS) / sheet (iPhone) for Morph Code:
/// 1) `변경사항`: working tree or branch diff and commit history, Fetch/Pull/Push/Stash, PR & CI status with failing
///    CI logs and review threads, syntax-highlighted unified or side-by-side diff with inline review comments,
///    stage/unstage/discard, AI commit message & amend, AI code review, worktrees.
/// 2) `파일`: Workspace file tree explorer and project artifacts.
/// 3) `터미널`: Multi-tab interactive ANSI PTY terminal with search, links, split panes, send-to-agent, clear, restart
///    and saved scripts.
/// 4) `프리뷰`: The project's dev server in a built-in web view.
public struct MorphCodeInspectorView: View {
    @Bindable var state: MorphAppState
    @Environment(\.openURL) private var openURL
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @AppStorage("morph.code.developerInspector") private var showDeveloperInspector = false
    @State private var lightboxImage: MorphLightboxImageItem?
    @State private var openedFile: MorphFileItem?
    @State private var inspectorWidth: CGFloat = 360

    // Changes
    @State private var showDetailedDiffs = false
    @State private var diffScope: InspectorDiffScope = .workingTree
    @State private var diffLayout: InspectorDiffLayout = .unified
    @State private var branchDiffBase: String?
    @State private var branchHunks: [String: [InspectorDiffHunk]] = [:]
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
    @State private var loadingCheckLogs: Set<String> = []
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

    // Files
    @State private var filesMode: InspectorFilesMode = .artifacts
    @State private var expandedTreeKeys: Set<String> = []

    // Terminal
    @State private var showAgentLog = false
    @State private var showTerminalSearch = false
    @State private var terminalSearchQuery = ""
    @State private var terminalSearchIndex = 0

    public init(state: MorphAppState) {
        self.state = state
    }

    private var activeThread: CodeThread? { state.selectedCodeThread }
    /// The open thread's project, or on the new-thread screen the folder project picked there.
    private var activeProject: CodeProject? {
        let projectId = activeThread?.projectId ?? state.codeNewThreadDraft?.projectId
        return state.codeProjects.first { $0.id == projectId }
    }
    private var activeGit: CodeGitStatus? {
        guard let pid = activeProject?.id else { return nil }
        return state.codeGitStatus(projectId: pid, threadId: activeThread?.id)
    }
    private var activeWorkDir: String? {
        if let wt = activeThread?.worktreePath, !wt.isEmpty { return wt }
        return activeProject?.workspacePath
    }
    private var isWide: Bool { inspectorWidth >= 540 }
    private var effectiveDiffLayout: InspectorDiffLayout { isWide ? diffLayout : .unified }

    private var visibleSections: [CodeInspectorSection] {
        showDeveloperInspector
            ? [.changes, .artifacts, .terminal, .preview, .sideChat]
            : [.preview, .artifacts, .changes, .sideChat]
    }

    private func sectionLabel(_ section: CodeInspectorSection) -> String {
        if showDeveloperInspector {
            return section.title
        }
        switch section {
        case .preview: return L("Preview")
        case .artifacts: return L("Artifacts")
        case .changes: return L("Changes")
        case .terminal, .sideChat: return section.title
        }
    }

    private var showsHeaderCloseButton: Bool {
        #if os(macOS)
        return true
        #else
        return horizontalSizeClass == .regular
        #endif
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                AnymorphSegmentControl(
                    items: visibleSections,
                    selection: $state.codeInspectorSection,
                    label: { sectionLabel($0) }
                )
                Spacer(minLength: 4)
                Button {
                    withAnimation(AnymorphMotion.fast) {
                        showDeveloperInspector.toggle()
                    }
                } label: {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(showDeveloperInspector ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                }
                .anymorphButton(size: .inline, appearance: showDeveloperInspector ? .light : .ghost, iconOnly: true)
                .help(showDeveloperInspector ? L("Hide Developer View") : L("Show Developer View"))
                .accessibilityLabel(L("Developer View"))
                .accessibilityAddTraits(showDeveloperInspector ? .isSelected : [])

                if showsHeaderCloseButton {
                    Button {
                        state.isCodeInspectorPresented = false
                    } label: {
                        MorphLucideIcon(.x, size: 13)
                    }
                    .morphRound(diameter: 26)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 52)
            .background {
                AnymorphColor.bgBase
                    .morphWindowTitlebar()
            }
            .overlay(alignment: .bottom) {
                Rectangle().fill(AnymorphColor.strokeLight).frame(height: 1)
            }

            MorphKeepAliveStack(
                active: state.codeInspectorSection,
                items: CodeInspectorSection.allCases
            ) { section in
                switch section {
                case .changes:
                    ScrollView {
                        changesPane
                            .padding(.horizontal, 14)
                            .padding(.vertical, 14)
                    }
                    .id("\(activeProject?.id ?? "")|\(activeThread?.id ?? "")|\(diffScope.rawValue)")
                    .scrollIndicators(.never)
                case .artifacts:
                    filesPane
                case .terminal:
                    terminalPane
                case .preview:
                    MorphWebPreviewView(state: state, project: activeProject, thread: activeThread)
                case .sideChat:
                    MorphCodeSideChatPane(state: state, parent: activeThread)
                }
            }
        }
        .background(AnymorphColor.bgBase)
        #if os(macOS)
        .onChange(of: state.codeInspectorSection) { _, _ in
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
        #endif
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { inspectorWidth = $0 }
        .onAppear {
            if !showDeveloperInspector && state.codeInspectorSection == .terminal {
                showDeveloperInspector = true
            }
        }
        .onChange(of: showDeveloperInspector) { _, isDev in
            if !isDev {
                if state.codeInspectorSection == .terminal {
                    state.codeInspectorSection = .preview
                }
                filesMode = .artifacts
            }
        }
        .morphImagePreview($lightboxImage)
        .morphFilePreview($openedFile, load: fileLoader) { message in
            state.showError(message)
        }
        #if os(iOS)
        .sheet(item: $state.codePendingFileViewer) { request in
            inspectorFileReader(request)
        }
        .morphNotices(state)
        #endif
        .morphDialog(item: $pendingMerge) { merge in
            MorphDialogContent(
                title: L("Merge PR #%@?", merge.number),
                message: L("Merge %2$@ into %3$@ using %1$@ and delete the remote branch.", merge.methodLabel, merge.head, merge.base),
                confirmTitle: L("Merge__v2")
            ) { _ in
                guard let pid = activeProject?.id else { return }
                _ = await state.mergeCodeGitPR(projectId: pid, threadId: activeThread?.id, number: merge.number, method: merge.method, deleteBranch: true)
            }
        }
        .task(id: "\(activeProject?.id ?? "")|\(activeThread?.id ?? "")|\(state.codeInspectorSection.rawValue)|\(state.localBridgeOnline)") {
            guard let pid = activeProject?.id else { return }
            let tid = activeThread?.id
            switch state.codeInspectorSection {
            case .changes:
                await state.refreshCodeGitStatus(projectId: pid, threadId: tid)
                if state.codeGitStatus(projectId: pid, threadId: tid)?.isRepo == true {
                    await state.refreshCodeGitPR(projectId: pid, threadId: tid)
                    await refreshOpenPRDetails(projectId: pid, threadId: tid)
                }
            case .terminal:
                if state.codeProjectScriptsByProject[pid] == nil {
                    await state.refreshCodeProjectScripts(projectId: pid)
                }
            case .artifacts:
                let rootKey = state.workspaceTreeKey(projectId: pid, threadId: tid, path: "")
                if state.codeWorkspaceTreeByKey[rootKey] == nil,
                   !state.codeWorkspaceTreeLoadingKeys.contains(rootKey) {
                    await state.loadCodeWorkspaceTree(projectId: pid, threadId: tid, path: "")
                }
            case .preview:
                if state.codeProjectScriptsByProject[pid] == nil {
                    await state.refreshCodeProjectScripts(projectId: pid)
                }
            case .sideChat:
                break
            }
        }
    }

    /// Loads a file of the open project, from this Mac or the server.
    private var fileLoader: (String) async -> Data? {
        let projectId = activeProject?.id
        let threadId = activeThread?.id
        let isLocal = projectId.map { state.isLocalCodeProject($0) } ?? false
        return { source in
            await state.loadCodeFileData(source: source, projectId: projectId, threadId: threadId, isLocal: isLocal)
        }
    }

    #if os(iOS)
    private func inspectorFileReader(_ request: CodeFileOpenRequest) -> some View {
        let name = (request.path as NSString).lastPathComponent
        let state = state
        return MorphFileReader(
            file: MorphFileItem(
                id: request.id.uuidString,
                name: name.isEmpty ? request.path : name,
                path: request.path,
                mimeType: nil,
                text: nil,
                source: request.path
            ),
            load: { source in
                await state.loadCodeFileData(
                    source: source,
                    projectId: request.projectId,
                    threadId: request.threadId,
                    isLocal: request.isLocal
                )
            },
            initialLine: request.line
        )
    }
    #endif

    // MARK: - Shared Controls

    private func toolButton(_ title: String, icon: String, detail: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            toolLabel(title, icon: icon, detail: detail)
        }
        .buttonStyle(.morphPlain)
    }

    private func toolLabel(_ title: String, icon: String, detail: String? = nil, showsChevron: Bool = false) -> some View {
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

    private func branchChip(_ title: String, prefix: String? = nil) -> some View {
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

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary, tabular: true)
    }

    /// Loads review threads and comments when the branch has an open PR.
    private func refreshOpenPRDetails(projectId: String, threadId: String?) async {
        guard let pr = state.codeGitPR(projectId: projectId, threadId: threadId)?.pr, pr.state.uppercased() == "OPEN" else { return }
        await state.refreshCodeGitPRDetails(projectId: projectId, threadId: threadId, number: pr.number)
    }

    private func groupedPanel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous).fill(AnymorphColor.bgGrouped))
    }
}

// MARK: - 1. Changes

extension MorphCodeInspectorView {
    @ViewBuilder
    private var changesPane: some View {
        if let proj = activeProject {
            let git = activeGit
            VStack(alignment: .leading, spacing: 14) {
                branchBar(proj: proj, git: git)

                #if os(macOS)
                if state.isLocalCodeProject(proj.id), let dir = activeWorkDir {
                    quickOpenBar(dir: dir)
                }
                #endif

                if let git, git.isRepo {
                    if showDeveloperInspector {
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
                } else if state.isLoadingCodeGit && git == nil {
                    HStack(spacing: 8) {
                        MorphRunningDots(dotSize: 2.2, spacing: 2.0)
                        Text(L("Checking Git status…"))
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                    }
                } else if git != nil {
                    Text(L("This folder is not a Git repository."))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                }
            }
            .task(id: "\(proj.id)|\(activeThread?.id ?? "")|\(diffScope.rawValue)|\(branchDiffBase ?? "")") {
                guard activeGit?.isRepo == true else { return }
                switch diffScope {
                case .workingTree:
                    break
                case .branch:
                    await state.refreshCodeGitBranchDiff(projectId: proj.id, threadId: activeThread?.id, base: branchDiffBase)
                case .commits:
                    await state.refreshCodeGitLog(projectId: proj.id, threadId: activeThread?.id)
                }
            }
            .onChange(of: state.codeGitBranchDiffByProject[proj.id]?.diff ?? "", initial: true) { _, diff in
                branchHunks = InspectorDiffParser.parseFiles(diff: diff)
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
                    Text(L("Changed files"))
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
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if let git, git.isRepo {
                        MorphDropdown(placement: .belowLeading, width: 280, name: "code-branch") {
                            MorphMenuSectionHeader(L("Branch"))
                            ForEach(git.branches, id: \.self) { br in
                                MorphMenuItem(br, isSelected: br == git.branch, id: "branch-\(br)") {
                                    Task { await state.checkoutCodeBranch(projectId: proj.id, threadId: activeThread?.id, branch: br) }
                                }
                            }
                        } label: {
                            branchChip(git.branch.isEmpty ? "HEAD" : git.branch)
                        }
                        .fixedSize()
                        .accessibilityLabel(L("Branch %@", git.branch.isEmpty ? "HEAD" : git.branch))
                    } else {
                        Text(proj.name)
                            .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgSecondary)
                            .lineLimit(1)
                    }

                    if git?.isRepo == true {
                        Button(showWorktreePanel ? L("Close Worktree") : L("Worktree")) {
                            withAnimation(AnymorphMotion.fast) { showWorktreePanel.toggle() }
                        }
                        .morphPill(.plain)
                        .fixedSize()
                    }
                }
            }

            Button {
                Task {
                    await state.refreshCodeGitStatus(projectId: proj.id, threadId: activeThread?.id)
                    await state.refreshCodeGitPR(projectId: proj.id, threadId: activeThread?.id)
                    await refreshOpenPRDetails(projectId: proj.id, threadId: activeThread?.id)
                    switch diffScope {
                    case .workingTree:
                        break
                    case .branch:
                        await state.refreshCodeGitBranchDiff(projectId: proj.id, threadId: activeThread?.id, base: branchDiffBase)
                    case .commits:
                        await state.refreshCodeGitLog(projectId: proj.id, threadId: activeThread?.id)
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

    #if os(macOS)
    private func quickOpenBar(dir: String) -> some View {
        HStack(spacing: 6) {
            toolButton("Finder", icon: "folder") {
                NSWorkspace.shared.open(URL(fileURLWithPath: dir))
            }
            toolButton("IDE", icon: "chevron.left.forwardslash.chevron.right") {
                openInPreferredIDE(dir: dir)
            }
            toolButton("External Terminal", icon: "terminal") {
                openInExternalTerminal(dir: dir)
            }
        }
    }

    private func openInPreferredIDE(dir: String) {
        let dirURL = URL(fileURLWithPath: dir)
        let bundleIDs = ["com.todesktop.230313mzl4w4u92", "com.microsoft.VSCode", "dev.zed.Zed"]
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
    #endif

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
                    MorphRunningDots(dotSize: 2.0, spacing: 2.0)
                }

                MorphDropdown(placement: .belowTrailing, width: 240, name: "code-stash") {
                    MorphMenuSectionHeader("Stash", status: stashCount > 0 ? "\(stashCount)" : nil)
                    MorphMenuItem(L("Stash Changes"), subtitle: L("Include untracked files"), icon: .symbol("tray.and.arrow.down"), isEnabled: !git.files.isEmpty, id: "stash-push") {
                        Task { await state.gitStashCode(projectId: projectId, threadId: tid, action: "push") }
                    }
                    MorphMenuItem(L("Restore"), subtitle: L("Pop latest stash"), icon: .symbol("tray.and.arrow.up"), isEnabled: stashCount > 0, id: "stash-pop") {
                        Task { await state.gitStashCode(projectId: projectId, threadId: tid, action: "pop") }
                    }
                    if let stashes = state.codeGitStashesByProject[projectId], !stashes.isEmpty {
                        MorphMenuDivider()
                        ForEach(stashes.prefix(5)) { entry in
                            MorphMenuNote("\(entry.ref) · \(entry.message)")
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
                MorphDropdown(placement: .belowTrailing, width: 260, name: "code-worktree-base") {
                    MorphMenuSectionHeader(L("Base Branch"))
                    ForEach(git.branches, id: \.self) { br in
                        MorphMenuItem(br, isSelected: br == base, id: "wt-base-\(br)") {
                            worktreeBaseBranch = br
                        }
                    }
                } label: {
                    branchChip(base.isEmpty ? "HEAD" : base, prefix: L("Base"))
                }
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
                    MorphDropdown(placement: .belowTrailing, width: 250, name: "code-worktree-apply") {
                        MorphMenuSectionHeader(L("Apply to Main"))
                        MorphMenuItem(L("Merge"), subtitle: L("Apply with a merge commit"), id: "wt-apply-merge") {
                            applyWorktree(projectId: projectId, path: worktree.path, target: mainBranch, mode: "merge")
                        }
                        MorphMenuItem(L("Squash"), subtitle: L("Combine into a single commit"), id: "wt-apply-squash") {
                            applyWorktree(projectId: projectId, path: worktree.path, target: mainBranch, mode: "squash")
                        }
                        MorphMenuItem(L("Patch"), subtitle: L("Apply changes without committing"), id: "wt-apply-patch") {
                            applyWorktree(projectId: projectId, path: worktree.path, target: mainBranch, mode: "patch")
                        }
                    } label: {
                        toolLabel(L("Apply to Main"), icon: "arrow.triangle.merge", showsChevron: true)
                    }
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
                    MorphDropdown(placement: .belowTrailing, width: 240, name: "code-pr-merge") {
                        MorphMenuSectionHeader(L("Merge Method"))
                        MorphMenuItem(L("Squash and Merge"), subtitle: L("Combine commits into one"), id: "pr-merge-squash") {
                            pendingMerge = InspectorPendingMerge(number: pr.number, method: "squash", head: pr.headBranch, base: pr.baseBranch)
                        }
                        MorphMenuItem(L("Merge Commit"), subtitle: L("Create a merge commit"), id: "pr-merge-merge") {
                            pendingMerge = InspectorPendingMerge(number: pr.number, method: "merge", head: pr.headBranch, base: pr.baseBranch)
                        }
                        MorphMenuItem(L("Rebase and Merge"), subtitle: L("Rebase commits onto base"), id: "pr-merge-rebase") {
                            pendingMerge = InspectorPendingMerge(number: pr.number, method: "rebase", head: pr.headBranch, base: pr.baseBranch)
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
                        MorphRunningDots(dotSize: 1.8, spacing: 1.8)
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
                    MorphDropdown(placement: .belowLeading, width: 260, name: "code-pr-base") {
                        MorphMenuSectionHeader(L("Base Branch__v2"))
                        ForEach(git.branches.filter { $0 != git.branch }, id: \.self) { br in
                            MorphMenuItem(br, isSelected: br == base, id: "pr-base-\(br)") {
                                prBaseDraft = br
                            }
                        }
                    } label: {
                        branchChip(base, prefix: "base")
                    }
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

    private func checkLogKey(projectId: String, number: Int, check: String) -> String {
        "\(projectId)|\(number)|\(check)"
    }

    private func checkRow(projectId: String, pr: CodeGitPullRequest, check: CodeGitCheckRun) -> some View {
        let key = checkLogKey(projectId: projectId, number: pr.number, check: check.name)
        let expanded = expandedCheckLogs.contains(key)
        let failed = InspectorCheckSummary.outcome(check) == .failed
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    toggleCheckLog(projectId: projectId, pr: pr, check: check)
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
                checkLogBlock(key: key)
            }
        }
    }

    @ViewBuilder
    private func checkLogBlock(key: String) -> some View {
        if let response = state.codeGitCILogsByKey[key] {
            let log = response.log.trimmingCharacters(in: .whitespacesAndNewlines)
            ScrollView {
                Text(log.isEmpty ? L("Log is empty.") : log)
                    .font(AnymorphFonts.font(.caption, weight: .base, monospaced: true))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .defaultScrollAnchor(.bottom)
            .frame(maxHeight: 220)
            .background(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous).fill(AnymorphColor.bgGrouped))
        } else if loadingCheckLogs.contains(key) {
            HStack(spacing: 6) {
                MorphRunningDots(dotSize: 2.0, spacing: 2.0)
                Text(L("Loading CI log…"))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
            }
        } else {
            Text(L("Failed to load CI log."))
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
        }
    }

    private func toggleCheckLog(projectId: String, pr: CodeGitPullRequest, check: CodeGitCheckRun) {
        let key = checkLogKey(projectId: projectId, number: pr.number, check: check.name)
        if expandedCheckLogs.contains(key) {
            expandedCheckLogs.remove(key)
            return
        }
        expandedCheckLogs.insert(key)
        guard state.codeGitCILogsByKey[key] == nil, !loadingCheckLogs.contains(key) else { return }
        loadingCheckLogs.insert(key)
        Task {
            _ = await state.fetchCodeGitPRCILogs(projectId: projectId, threadId: activeThread?.id, number: pr.number, check: check.name)
            loadingCheckLogs.remove(key)
        }
    }

    /// Puts the failed check and the end of its log into the composer as a fix request.
    private func instructCIFix(projectId: String, pr: CodeGitPullRequest, check: CodeGitCheckRun) {
        let key = checkLogKey(projectId: projectId, number: pr.number, check: check.name)
        Task {
            var log = state.codeGitCILogsByKey[key]?.log
            if log == nil {
                log = await state.fetchCodeGitPRCILogs(projectId: projectId, threadId: activeThread?.id, number: pr.number, check: check.name)?.log
            }
            let tail = (log ?? "")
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
                        MorphRunningDots(dotSize: 2.0, spacing: 2.0)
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
                    Task { await state.unstageCodeGit(projectId: projectId, threadId: activeThread?.id, all: true) }
                }
            }

            commitBox(projectId: projectId, hasStaged: !stagedFiles.isEmpty)

            if !unstagedFiles.isEmpty {
                gitFileGroup(
                    title: L("Changes (%@)", unstagedFiles.count),
                    files: unstagedFiles,
                    mode: .unstaged,
                    projectId: projectId,
                    bulkLabel: L("Stage All")
                ) {
                    Task { await state.stageCodeGit(projectId: projectId, threadId: activeThread?.id, all: true) }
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
                            MorphRunningDots(dotSize: 2.0, spacing: 2.0)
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
        if let diff = state.codeGitBranchDiffByProject[projectId] {
            let base = branchDiffBase ?? diff.baseBranch
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    MorphDropdown(placement: .belowLeading, width: 260, name: "code-branch-diff-base") {
                        MorphMenuSectionHeader(L("Compare Base Branch"))
                        ForEach((git?.branches ?? []).filter { $0 != diff.headBranch }, id: \.self) { br in
                            MorphMenuItem(br, isSelected: br == base, id: "diff-base-\(br)") {
                                branchDiffBase = br
                            }
                        }
                    } label: {
                        branchChip(base, prefix: "base")
                    }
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
                MorphRunningDots(dotSize: 2.2, spacing: 2.0)
                Text(L("Loading branch comparison…"))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
            }
        }
    }

    // MARK: Commit history

    @ViewBuilder
    private func commitHistory(projectId: String) -> some View {
        let commits = state.codeGitCommitLogByProject[projectId] ?? []
        if commits.isEmpty {
            if state.isLoadingCodeCommitLog {
                HStack(spacing: 8) {
                    MorphRunningDots(dotSize: 2.2, spacing: 2.0)
                    Text(L("Loading commit history…"))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                }
            } else {
                Text(L("No commit history."))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    sectionTitle(L("Recent Commits (%@)", commits.count))
                    Spacer(minLength: 4)
                    if state.isLoadingCodeCommitLog {
                        MorphRunningDots(dotSize: 2.0, spacing: 2.0)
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
                MorphRunningDots(dotSize: 2.0, spacing: 2.0)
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
                commitHunks[sha] = InspectorDiffParser.parseFiles(diff: diff.diff)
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
                MorphRunningDots(dotSize: 2.2, spacing: 2.0)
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
                            MorphRunningDots(dotSize: 2.0, spacing: 2.0)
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
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                sectionTitle(title)
                Spacer()
                if let bulkLabel, let bulkAction {
                    Button(bulkLabel, action: bulkAction)
                        .buttonStyle(.morphPlain)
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
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    toggleFileExpand(key: key, projectId: projectId, path: file.path, mode: mode)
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
                case .unstaged:
                    Button {
                        Task { await state.stageCodeGit(projectId: projectId, threadId: tid, path: file.path) }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                    .help(L("Stage"))

                    Button {
                        Task { await state.revertCodeFile(projectId: projectId, threadId: tid, path: file.path) }
                    } label: {
                        MorphLucideIcon(.undo, size: 11.5)
                    }
                    .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                    .help(L("Discard file changes"))
                case .branch:
                    EmptyView()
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

    @ViewBuilder
    private func workingTreeDiff(projectId: String, path: String, staged: Bool) -> some View {
        if let fileDiff = state.cachedCodeGitFileDiff(projectId: projectId, threadId: activeThread?.id, path: path, staged: staged) {
            if fileDiff.hunks.isEmpty {
                Text(L("No text diff to display."))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    .padding(10)
            } else {
                let tid = activeThread?.id
                let canAct = fileDiff.untracked != true
                hunkList(path: path, hunks: fileDiff.hunks.map(InspectorDiffHunk.init(gitHunk:))) { hunk in
                    guard canAct else { return [] }
                    if staged {
                        return [
                            InspectorHunkAction(id: "unstage", title: L("Unstage__v2"), isProminent: false) {
                                Task { await state.unstageCodeGit(projectId: projectId, threadId: tid, path: path, hunkIndex: hunk.index) }
                            },
                        ]
                    }
                    return [
                        InspectorHunkAction(id: "stage", title: L("Stage"), isProminent: true) {
                            Task { await state.stageCodeGit(projectId: projectId, threadId: tid, path: path, hunkIndex: hunk.index) }
                        },
                        InspectorHunkAction(id: "discard", title: L("Revert"), isProminent: false) {
                            Task { await state.discardCodeGitHunk(projectId: projectId, threadId: tid, path: path, hunkIndex: hunk.index) }
                        },
                    ]
                }
            }
        } else {
            HStack(spacing: 6) {
                MorphRunningDots(dotSize: 2.0, spacing: 2.0)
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

    private func hunkList(path: String, hunks: [InspectorDiffHunk], actions: @escaping (InspectorDiffHunk) -> [InspectorHunkAction]) -> some View {
        let language = MorphSyntaxHighlighter.detectLanguage(hint: nil, filePath: path)
        let layout = effectiveDiffLayout
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(hunks) { hunk in
                InspectorHunkView(
                    hunk: hunk,
                    path: path,
                    language: language,
                    layout: layout,
                    actions: actions(hunk)
                ) { lineRange, snippet, instruction in
                    state.insertReviewCommentIntoComposer(path: path, lineRange: lineRange, diffSnippet: snippet, instruction: instruction)
                }
                if hunk.id != hunks.last?.id {
                    AnymorphDivider()
                }
            }
        }
    }

    private func toggleFileExpand(key: String, projectId: String, path: String, mode: FileGroupMode) {
        if expandedFileKeys.contains(key) {
            expandedFileKeys.remove(key)
        } else {
            expandedFileKeys.insert(key)
            guard mode != .branch else { return }
            let staged = mode == .staged
            Task { await state.fetchCodeGitFileDiff(projectId: projectId, threadId: activeThread?.id, path: path, staged: staged) }
        }
    }
}

// MARK: - 2. Files (Workspace Tree + Artifacts)

extension MorphCodeInspectorView {
    private struct TreeRow: Identifiable {
        let id: String
        let entry: CodeWorkspaceTreeEntry?
        let depth: Int
        var loadingPath: String? = nil
    }

    private var filesPane: some View {
        let activeMode: InspectorFilesMode = showDeveloperInspector ? filesMode : .artifacts
        return VStack(spacing: 0) {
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
                            MorphRunningDots(dotSize: 2.0, spacing: 2.0)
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
            .id("\(activeProject?.id ?? "")|\(activeThread?.id ?? "")|\(activeMode.rawValue)")
            .scrollIndicators(.never)
        }
        .task(id: "\(activeProject?.id ?? "")|\(activeThread?.id ?? "")|\(activeMode.rawValue)|\(state.localBridgeOnline)") {
            guard activeMode == .tree, let pid = activeProject?.id else { return }
            let tid = activeThread?.id
            let rootKey = state.workspaceTreeKey(projectId: pid, threadId: tid, path: "")
            if state.codeWorkspaceTreeByKey[rootKey] == nil,
               !state.codeWorkspaceTreeLoadingKeys.contains(rootKey) {
                await state.loadCodeWorkspaceTree(projectId: pid, threadId: tid, path: "")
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
                    MorphRunningDots(dotSize: 2.2, spacing: 2.0)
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
            let sorted = entries.sorted { lhs, rhs in
                if lhs.isDir != rhs.isDir { return lhs.isDir }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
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
                        state.openCodeFileInReader(projectId: projectId, threadId: threadId, path: entry.path, line: nil)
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
                    #if os(macOS)
                    if let localURL = state.resolveLocalCodeFileURL(
                        source: entry.path,
                        projectId: projectId,
                        threadId: threadId,
                        isLocal: state.isLocalCodeProject(projectId)
                    ) {
                        Button(L("Reveal in Finder")) {
                            NSWorkspace.shared.activateFileViewerSelecting([localURL])
                        }
                    }
                    #endif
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
                    MorphRunningDots(dotSize: 1.8, spacing: 1.8)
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
        if state.codeWorkspaceTreeByKey[key] == nil {
            Task { await state.loadCodeWorkspaceTree(projectId: projectId, threadId: threadId, path: entry.path) }
        }
    }

    private func reloadTree(projectId: String) {
        let tid = activeThread?.id
        let prefix = state.workspaceTreeKey(projectId: projectId, threadId: tid, path: "")
        let expandedPaths = expandedTreeKeys
            .filter { $0.hasPrefix(prefix) }
            .map { String($0.dropFirst(prefix.count)) }
        Task {
            await state.loadCodeWorkspaceTree(projectId: projectId, threadId: tid, path: "")
            for path in expandedPaths where !path.isEmpty {
                await state.loadCodeWorkspaceTree(projectId: projectId, threadId: tid, path: path)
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
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Documents & Artifacts"))
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)

            let items = state.codeArtifacts.filter { art in
                guard let pid = activeProject?.id else { return true }
                return art.projectId == pid
            }

            if items.isEmpty {
                Text(L("No artifacts created in this project yet."))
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
                                    lightboxImage = MorphLightboxImageItem(title: art.name, data: data)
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
                        openArtifact(art)
                    }
                    .accessibilityElement(children: isImage ? .contain : .combine)
                    .accessibilityAddTraits(isImage ? [] : .isButton)
                }
            }
        }
    }

    private func openArtifact(_ art: CodeArtifact) {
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
}

// MARK: - 3. Multi-Tab Interactive Terminal

extension MorphCodeInspectorView {
    private var terminalPane: some View {
        let pid = activeProject?.id ?? ""
        let threadId = activeThread?.id
        let tabs = pid.isEmpty ? [] : state.terminalTabs(projectId: pid, threadId: threadId)
        let activeKey = pid.isEmpty ? "" : state.activeTerminalSessionKey(projectId: pid, threadId: threadId)
        let activeTabId = tabs.first(where: { $0.sessionKey == activeKey })?.id
        let session = state.codeTerminalSessions[activeKey]

        return VStack(spacing: 0) {
            terminalTabBar(tabs: tabs, activeTabId: activeTabId, activeKey: activeKey, projectId: pid, threadId: threadId)
            terminalActionBar(session: session, sessionKey: activeKey, projectId: pid, threadId: threadId)

            if pid.isEmpty {
                Text(L("Select a project to open Terminal."))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(14)
            } else {
                InspectorTerminalArea(
                    state: state,
                    primaryKey: activeKey,
                    splitKey: state.codeTerminalSplitKeyByPrimary[activeKey],
                    projectId: pid,
                    threadId: threadId,
                    isWide: isWide,
                    isSearchVisible: $showTerminalSearch,
                    query: $terminalSearchQuery,
                    activeIndex: $terminalSearchIndex,
                    onOpenURL: { url in openTerminalURL(url, projectId: pid, threadId: threadId) },
                    onOpenFileLink: { path, line in openTerminalFile(path: path, line: line, projectId: pid, threadId: threadId) }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            agentLogSection
        }
        .task(id: "terminal|\(pid)|\(threadId ?? "")|\(activeKey)") {
            guard !pid.isEmpty, !activeKey.isEmpty else { return }
            let cursor = state.codeTerminalCursorByKey[activeKey]
            await state.ensureCodeTerminalSession(
                sessionKey: activeKey,
                projectId: pid,
                threadId: threadId,
                cols: cursor?.columns ?? 100,
                rows: cursor?.rows ?? 28
            )
        }
        #if DEBUG
        .onChange(of: MorphInspectorQA.shared.terminalSearch) { _, query in
            guard let query else { return }
            MorphInspectorQA.shared.terminalSearch = nil
            terminalSearchQuery = query
            showTerminalSearch = true
        }
        #endif
    }

    /// Opens a link clicked in the terminal: local dev servers in the preview tab, web pages in the browser, files in the
    /// code reader.
    private func openTerminalURL(_ url: URL, projectId: String, threadId: String?) {
        if url.isFileURL {
            openTerminalFile(path: url.path, line: nil, projectId: projectId, threadId: threadId)
            return
        }
        let host = (url.host() ?? "").lowercased()
        if ["localhost", "127.0.0.1", "0.0.0.0", "::1", "[::1]"].contains(host) {
            state.codePreviewURLByProject[projectId] = MorphWebPreviewView.normalizedURL(url.absoluteString)?.absoluteString ?? url.absoluteString
            state.codeInspectorSection = .preview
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

    private func terminalTabBar(tabs: [CodeTerminalTab], activeTabId: String?, activeKey: String, projectId: String, threadId: String?) -> some View {
        let isSplit = state.codeTerminalSplitKeyByPrimary[activeKey] != nil
        return HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(tabs) { tab in
                        terminalTabChip(tab, isActive: tab.id == activeTabId, canClose: tabs.count > 1, projectId: projectId, threadId: threadId)
                    }
                }
            }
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
            #if os(iOS)
            .keyboardShortcut("f", modifiers: .command)
            #endif
            .help(L("Find in Terminal (⌘F)"))

            Button {
                guard !projectId.isEmpty, !activeKey.isEmpty else { return }
                Task {
                    if isSplit {
                        await state.closeCodeTerminalSplit(primaryKey: activeKey, projectId: projectId)
                    } else {
                        await state.openCodeTerminalSplit(primaryKey: activeKey, projectId: projectId, threadId: threadId)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isWide ? "rectangle.split.2x1" : "rectangle.split.1x2")
                        .font(.system(size: 10.5, weight: .medium))
                    Text(L("Split"))
                }
            }
            .anymorphButton(size: .inline, appearance: isSplit ? .secondary : .ghost)
            .disabled(projectId.isEmpty)
            .help(isSplit ? L("Close split") : L("Split Terminal"))
            .accessibilityAddTraits(isSplit ? .isSelected : [])

            Button {
                guard !projectId.isEmpty else { return }
                Task { await state.createAdditionalTerminalTab(projectId: projectId, threadId: threadId) }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgSecondary)
            }
            .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
            .disabled(projectId.isEmpty)
            .help(L("New Terminal tab"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .overlay(alignment: .bottom) { AnymorphDivider() }
    }

    private func terminalTabChip(_ tab: CodeTerminalTab, isActive: Bool, canClose: Bool, projectId: String, threadId: String?) -> some View {
        let running = state.codeTerminalSessions[tab.sessionKey]?.running == true
        return HStack(spacing: 5) {
            Button {
                state.selectTerminalTab(tab.id, projectId: projectId, threadId: threadId)
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(running ? AnymorphColor.fgPrimary : AnymorphColor.fgQuaternary)
                        .frame(width: 5, height: 5)
                    Text(tab.title)
                        .anymorphText(.caption, weight: isActive ? .strong : .emphasis, color: isActive ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
            if canClose {
                Button {
                    Task {
                        await state.closeCodeTerminalSplit(primaryKey: tab.sessionKey, projectId: projectId)
                        await state.closeTerminalTab(tab.id, projectId: projectId, threadId: threadId)
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(AnymorphColor.fgQuaternary)
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .help(L("Close tab"))
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                .fill(isActive ? AnymorphColor.bgSelected : Color.clear)
        )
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

                if !scripts.isEmpty {
                    MorphDropdown(placement: .belowTrailing, width: 280, name: "code-terminal-scripts") {
                        MorphMenuSectionHeader(L("Project Scripts"))
                        ForEach(scripts) { script in
                            MorphMenuItem(script.name, subtitle: script.command, icon: .symbol("play"), isEnabled: running, id: "script-\(script.id)") {
                                Task { await state.sendCodeTerminalInput(sessionKey: sessionKey, projectId: projectId, data: script.command + "\r") }
                            }
                        }
                    } label: {
                        toolLabel(L("Scripts"), icon: "play", showsChevron: true)
                    }
                    .fixedSize()
                    .disabled(projectId.isEmpty)
                }

                Button {
                    state.sendTerminalOutputToAgent(sessionKey: sessionKey)
                } label: {
                    toolLabel("Send to agent", icon: "paperplane")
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
                    guard !projectId.isEmpty else { return }
                    let cursor = state.codeTerminalCursorByKey[sessionKey]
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
                .help(L("Restart Terminal session"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .overlay(alignment: .bottom) { AnymorphDivider() }
    }

    @ViewBuilder
    private var agentLogSection: some View {
        let termBlocks = Array(
            (activeThread.flatMap { state.codeMessagesByThread[$0.id] } ?? [])
                .flatMap { $0.blocks ?? [] }
                .filter { $0.kind == "terminal" }
                .suffix(6)
        )
        if !termBlocks.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(AnymorphMotion.fast) { showAgentLog.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showAgentLog ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(AnymorphColor.fgQuaternary)
                        Text(L("Agent command history (%@)", termBlocks.count))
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
                        VStack(alignment: .leading, spacing: 8) {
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
                                    if let out = blk.stdout, !out.isEmpty {
                                        Text(out)
                                            .font(AnymorphFonts.font(.caption, weight: .base, monospaced: true))
                                            .foregroundStyle(AnymorphColor.fgSecondary)
                                            .textSelection(.enabled)
                                    }
                                    if let errOut = blk.stderr, !errOut.isEmpty {
                                        Text(errOut)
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
/// It reads the terminal snapshot itself so search results and links follow new output.
struct InspectorTerminalArea: View {
    @Bindable var state: MorphAppState
    let primaryKey: String
    let splitKey: String?
    let projectId: String
    let threadId: String?
    let isWide: Bool
    @Binding var isSearchVisible: Bool
    @Binding var query: String
    @Binding var activeIndex: Int
    let onOpenURL: (URL) -> Void
    let onOpenFileLink: (String, Int?) -> Void

    var body: some View {
        let _ = state.codeTerminalStyledLines[primaryKey]
        let matches = isSearchVisible && !query.isEmpty ? state.searchCodeTerminal(sessionKey: primaryKey, query: query) : []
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
                        .task(id: splitKey) {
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
        let _ = state.codeTerminalStyledLines[sessionKey]
        return MorphTerminalView(
            state: state,
            sessionKey: sessionKey,
            projectId: projectId,
            searchMatches: matches,
            activeSearchMatchIndex: activeIndex,
            links: state.detectCodeTerminalLinks(sessionKey: sessionKey),
            mouseTrackingMode: state.codeTerminalMouseModeByKey[sessionKey] ?? .none,
            sgrMouseMode: state.codeTerminalSGRMouseByKey[sessionKey] ?? false,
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
                                .font(.system(size: 8, weight: .bold))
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

struct InspectorDiffHunk: Identifiable, Equatable {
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

struct InspectorDiffRow: Identifiable, Equatable {
    enum Kind { case context, add, remove, meta }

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

struct InspectorHunkAction: Identifiable {
    let id: String
    let title: String
    let isProminent: Bool
    let perform: () -> Void
}

/// Bounded MainActor cache for parsed diff rows, split pairs, and syntax-highlighted lines in `InspectorHunkView`
/// so mouse hover never re-parses or re-tokenizes diff lines.
@MainActor
private final class InspectorHunkRenderCache {
    static let shared = InspectorHunkRenderCache()

    struct CachedHunk {
        let rows: [InspectorDiffRow]
        let splitRows: [InspectorSplitRow]
        let gutter: CGFloat
        let attributedByRowId: [Int: AttributedString]
    }

    private struct Key: Hashable {
        let header: String
        let oldStart: Int
        let newStart: Int
        let bodyHash: Int
        let bodyCount: Int
        let exactBody: String?
        let language: String
    }

    private struct Entry {
        let value: CachedHunk
        var lastUsed: UInt64
    }

    private var entries: [Key: Entry] = [:]
    private var tick: UInt64 = 0
    private let maxEntries = 128

    func cached(for hunk: InspectorDiffHunk, language: String, fontSize: CGFloat) -> CachedHunk {
        var hasher = Hasher()
        var totalUTF8 = 0
        for line in hunk.body {
            hasher.combine(line)
            totalUTF8 += line.utf8.count + 1
        }
        let exactBody: String? = totalUTF8 <= 32_768 ? hunk.body.joined(separator: "\n") : nil
        let key = Key(
            header: hunk.header,
            oldStart: hunk.oldStart,
            newStart: hunk.newStart,
            bodyHash: hasher.finalize(),
            bodyCount: hunk.body.count,
            exactBody: exactBody,
            language: language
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
        var attributedByRowId: [Int: AttributedString] = [:]
        attributedByRowId.reserveCapacity(rows.count)
        for row in rows where row.kind != .meta && !row.text.isEmpty {
            let tokens = MorphSyntaxHighlighter.tokenize(row.text, language: language).first ?? [SyntaxToken(text: row.text, kind: .plain)]
            attributedByRowId[row.id] = MorphSyntaxPalette.attributedLine(tokens, fontSize: fontSize)
        }

        let value = CachedHunk(rows: rows, splitRows: splitRows, gutter: gutter, attributedByRowId: attributedByRowId)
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

struct InspectorHunkView: View {
    let hunk: InspectorDiffHunk
    let path: String
    let language: String
    let layout: InspectorDiffLayout
    let actions: [InspectorHunkAction]
    let onReview: (_ lineRange: String?, _ snippet: String, _ instruction: String) -> Void

    /// -1 for the whole hunk, otherwise the row id the review box opens under.
    @State private var reviewAnchor: Int?
    @State private var reviewDraft = ""
    @State private var hoveredRow: Int?

    private static let codeFontSize: CGFloat = 11.5
    private static let hunkAnchor = -1

    var body: some View {
        let cached = InspectorHunkRenderCache.shared.cached(for: hunk, language: language, fontSize: Self.codeFontSize)
        let rows = cached.rows
        let gutter = cached.gutter
        VStack(alignment: .leading, spacing: 0) {
            header
            if reviewAnchor == Self.hunkAnchor {
                reviewBox(lineRange: hunkRange(rows), snippet: hunk.patchText)
            }
            if layout == .split {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(cached.splitRows) { pair in
                        splitRow(pair, gutter: gutter, attributed: cached.attributedByRowId)
                        if let anchor = pair.anchor, reviewAnchor == anchor.id {
                            reviewBox(lineRange: anchor.lineLabel, snippet: [pair.left?.rawLine, pair.right?.rawLine].compactMap { $0 }.uniqued().joined(separator: "\n"))
                        }
                    }
                }
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        unifiedRow(row, gutter: gutter, attributed: cached.attributedByRowId)
                        if reviewAnchor == row.id {
                            reviewBox(lineRange: row.lineLabel, snippet: row.rawLine)
                        }
                    }
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text(hunk.header)
                .anymorphText(.caption, weight: .emphasis, color: MorphSyntaxPalette.diffHeaderFg, monospaced: true)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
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
            .font(.system(size: 10.5, design: .monospaced))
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
        let tokens = MorphSyntaxHighlighter.tokenize(row.text, language: language).first ?? [SyntaxToken(text: row.text, kind: .plain)]
        return Text(MorphSyntaxPalette.attributedLine(tokens, fontSize: Self.codeFontSize))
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

    private func unifiedRow(_ row: InspectorDiffRow, gutter: CGFloat, attributed: [Int: AttributedString]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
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
        .overlay(alignment: .topTrailing) {
            if hoveredRow == row.id, reviewAnchor != row.id, row.kind != .meta {
                lineReviewButton(row.id)
            }
        }
        .onHover { inside in
            if inside {
                hoveredRow = row.id
            } else if hoveredRow == row.id {
                hoveredRow = nil
            }
        }
        .contextMenu {
            if row.kind != .meta {
                Button(L("Request Change on This Line")) { openReview(row.id) }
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

    private func splitRow(_ pair: InspectorSplitRow, gutter: CGFloat, attributed: [Int: AttributedString]) -> some View {
        HStack(alignment: .top, spacing: 0) {
            splitHalf(pair.left, isOld: true, gutter: gutter, attributed: attributed)
            Rectangle().fill(AnymorphColor.strokeLight).frame(width: 1)
            splitHalf(pair.right, isOld: false, gutter: gutter, attributed: attributed)
        }
        .fixedSize(horizontal: false, vertical: true)
        .overlay(alignment: .topTrailing) {
            if let anchor = pair.anchor, hoveredRow == anchor.id, reviewAnchor != anchor.id, anchor.kind != .meta {
                lineReviewButton(anchor.id)
            }
        }
        .onHover { inside in
            guard let anchor = pair.anchor else { return }
            if inside {
                hoveredRow = anchor.id
            } else if hoveredRow == anchor.id {
                hoveredRow = nil
            }
        }
        .contextMenu {
            if let anchor = pair.anchor, anchor.kind != .meta {
                Button(L("Request Change on This Line")) { openReview(anchor.id) }
            }
        }
    }

    private func lineReviewButton(_ rowId: Int) -> some View {
        Button {
            openReview(rowId)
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
        .help(L("Request Change on This Line"))
    }

    private func reviewBox(lineRange: String?, snippet: String) -> some View {
        let fileName = URL(fileURLWithPath: path).lastPathComponent
        let trimmed = reviewDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 6) {
            Text(lineRange.map { L("Request Change: %1$@:%2$@", fileName, $0) } ?? L("Request Change: %@", fileName))
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary, monospaced: true)
            HStack(spacing: 6) {
                AnymorphTextField(L("Describe the change to request…"), text: $reviewDraft, appearance: .outlined, focusOnAppear: true) {
                    submitReview(lineRange: lineRange, snippet: snippet)
                }
                Button(L("Add")) { submitReview(lineRange: lineRange, snippet: snippet) }
                    .morphPill(.primary)
                    .disabled(trimmed.isEmpty)
                Button {
                    reviewAnchor = nil
                    reviewDraft = ""
                } label: {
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

    private func openReview(_ anchor: Int) {
        withAnimation(AnymorphMotion.fast) {
            if reviewAnchor != anchor { reviewDraft = "" }
            reviewAnchor = anchor
        }
    }

    private func submitReview(lineRange: String?, snippet: String) {
        let instruction = reviewDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty else { return }
        onReview(lineRange, snippet, instruction)
        reviewDraft = ""
        reviewAnchor = nil
    }

    private func hunkRange(_ rows: [InspectorDiffRow]) -> String? {
        let lines = rows.compactMap(\.newLine)
        let source = lines.isEmpty ? rows.compactMap(\.oldLine) : lines
        guard let lo = source.min(), let hi = source.max() else { return nil }
        return lo == hi ? "\(lo)" : "\(lo)-\(hi)"
    }
}

private extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

#if DEBUG
/// QA screenshots only: opens the terminal's search bar with a query.
@MainActor
@Observable
final class MorphInspectorQA {
    static let shared = MorphInspectorQA()
    var terminalSearch: String?
}
#endif
