import SwiftUI
import MorphCore

/// ⌘K: quick jump across Morph Code threads, FTS5 message search, projects, and quick actions.
public struct CommandPaletteView: View {
    @Bindable var state: MorphAppState
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var highlighted = 0
    @FocusState private var searchFocused: Bool

    public init(state: MorphAppState) {
        self.state = state
    }

    enum CodeQuickAction: String, CaseIterable {
        case newThread
        case sideChat
        case openChanges
        case openTerminal
        case openPreview
        case forkThread
        case cycleMode
        case compact
        case findInThread
        case harnessSettings
        case importCLISession
        case openArchive

        var title: String {
            switch self {
            case .newThread: return L("New Thread")
            case .sideChat: return L("Open Side Chat")
            case .openChanges: return L("Open Changes (Git Diff)")
            case .openTerminal: return L("Open Interactive Terminal")
            case .openPreview: return L("Open Web Preview")
            case .forkThread: return L("Fork Current Thread")
            case .cycleMode: return L("Cycle Permission Mode (Default / Plan / Full)")
            case .compact: return L("Compact Context (/compact)")
            case .findInThread: return L("Find in Thread")
            case .harnessSettings: return L("Open Harness & MCP Settings")
            case .importCLISession: return L("Import Local CLI Sessions (Claude Code / Codex)")
            case .openArchive: return L("Open Archive")
            }
        }

        var detail: String {
            switch self {
            case .newThread: return "⌘N · Start a new coding thread"
            case .sideChat: return L("⌘⌥S · Ask about the thread without interrupting it")
            case .openChanges: return "⌘⇧G · Diff, staging, and commit"
            case .openTerminal: return "⌘⇧T · Integrated PTY shell"
            case .openPreview: return "⌘⇧P · Live local dev server preview"
            case .forkThread: return L("Branch the current conversation into a new thread")
            case .cycleMode: return "⇧Tab · Switch approval behavior"
            case .compact: return L("Summarize conversation to free context window")
            case .findInThread: return "⌘F · Search messages in the active thread"
            case .harnessSettings: return L("MCP servers, AGENTS.md, Skills, and Scripts")
            case .importCLISession: return "⌘⇧I · Import sessions from Claude Code or Codex CLI"
            case .openArchive: return L("View and restore archived or snoozed threads")
            }
        }

        var icon: String {
            switch self {
            case .newThread: return "plus.bubble"
            case .sideChat: return "bubble.left.and.bubble.right"
            case .openChanges: return "doc.badge.gearshape"
            case .openTerminal: return "terminal"
            case .openPreview: return "safari"
            case .forkThread: return "arrow.triangle.branch"
            case .cycleMode: return "shield"
            case .compact: return "rectangle.compress.vertical"
            case .findInThread: return "text.magnifyingglass"
            case .harnessSettings: return "wrench.and.screwdriver"
            case .importCLISession: return "square.and.arrow.down"
            case .openArchive: return "archivebox"
            }
        }
    }

    enum PaletteItem: Identifiable {
        case codeAction(CodeQuickAction)
        case codeThread(CodeThread, projectName: String)
        case codeProject(CodeProject)
        case codeMessage(CodeSearchHit)

        var id: String {
            switch self {
            case .codeAction(let a): return "code-act:" + a.rawValue
            case .codeThread(let th, _): return "code-th:" + th.id
            case .codeProject(let p): return "code-proj:" + p.id
            case .codeMessage(let hit): return "code-msg:" + hit.threadId
            }
        }

        var isCodeMessage: Bool {
            if case .codeMessage = self { return true }
            return false
        }
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var items: [PaletteItem] {
        let q = trimmedQuery.lowercased()
        let projectsById = Dictionary(state.codeProjects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        if q.isEmpty {
            var quick: [PaletteItem] = CodeQuickAction.allCases.map { .codeAction($0) }
            let active = state.listedCodeThreads
                .filter { $0.isActiveForTriage() }
                .sorted { a, b in
                    let sa = state.codeVisualStatus(of: a)
                    let sb = state.codeVisualStatus(of: b)
                    if sa != sb { return sa < sb }
                    return CodeThread.newestFirst(a, b)
                }
            for th in active.prefix(6) {
                quick.append(.codeThread(th, projectName: projectsById[th.projectId]?.name ?? "Workspace"))
            }
            return quick
        }

        var result: [PaletteItem] = []

        for action in CodeQuickAction.allCases where action.title.lowercased().contains(q) || action.detail.lowercased().contains(q) {
            result.append(.codeAction(action))
        }

        var titleMatchedThreadIds = Set<String>()
        for th in state.listedCodeThreads {
            let projName = projectsById[th.projectId]?.name ?? ""
            if th.title.lowercased().contains(q) || projName.lowercased().contains(q) || (th.branch?.lowercased().contains(q) ?? false) {
                result.append(.codeThread(th, projectName: projName))
                titleMatchedThreadIds.insert(th.id)
            }
        }
        for proj in state.codeFolderProjects where proj.name.lowercased().contains(q) || proj.workspacePath.lowercased().contains(q) {
            result.append(.codeProject(proj))
        }

        // Side chats live in their parent's side panel, so their messages are no search results of their own.
        let knownThreadIds = Set(state.codeThreads.lazy.filter { !$0.isSideChat }.map(\.id))
        var seenMessageThreads = Set<String>()
        var messageItems: [PaletteItem] = []
        for hit in state.codeSearchHits where hit.kind == "message" {
            guard knownThreadIds.contains(hit.threadId),
                  !titleMatchedThreadIds.contains(hit.threadId),
                  seenMessageThreads.insert(hit.threadId).inserted else { continue }
            messageItems.append(.codeMessage(hit))
            if messageItems.count >= 8 { break }
        }
        result.append(contentsOf: messageItems)

        return Array(result.prefix(22))
    }

    public var body: some View {
        let currentItems = items
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                TextField(L("Search threads, messages, projects, or actions…"), text: $query)
                    .textFieldStyle(.plain)
                    .font(AnymorphFonts.font(.subhead, weight: .base))
                    .foregroundStyle(AnymorphColor.fgPrimary)
                    .focused($searchFocused)
                    .onSubmit { run(currentItems.indices.contains(highlighted) ? currentItems[highlighted] : nil) }
                Text("esc")
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgQuaternary, monospaced: true)
            }
            .padding(.horizontal, 18)
            .frame(height: 54)

            if !currentItems.isEmpty {
                AnymorphDivider()
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(currentItems.enumerated()), id: \.element.id) { index, item in
                            if item.isCodeMessage, index == currentItems.firstIndex(where: \.isCodeMessage) {
                                Text(L("Messages"))
                                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10)
                                    .padding(.top, index == 0 ? 2 : 8)
                                    .padding(.bottom, 2)
                            }
                            Button {
                                run(item)
                            } label: {
                                row(item, isHighlighted: index == highlighted)
                            }
                            .buttonStyle(.morphPlain)
                            .onHover { inside in
                                if inside { highlighted = index }
                            }
                        }
                    }
                    .padding(8)
                }
                .frame(maxHeight: 380)
            }
        }
        .frame(width: 600)
        .fixedSize(horizontal: false, vertical: true)
        .focusEffectDisabled()
        .background(AnymorphColor.bgBase)
        .onAppear { searchFocused = true }
        .onChange(of: query) { _, _ in
            highlighted = 0
        }
        .task(id: query) {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                state.runCodeFullTextSearch(query: "")
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
            state.runCodeFullTextSearch(query: trimmed)
        }
        .onKeyPress(.downArrow) {
            highlighted = min(highlighted + 1, max(0, currentItems.count - 1))
            return .handled
        }
        .onKeyPress(.upArrow) {
            highlighted = max(highlighted - 1, 0)
            return .handled
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
    }

    private func row(_ item: PaletteItem, isHighlighted: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon(for: item))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(AnymorphColor.fgSecondary)
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 1) {
                Text(title(for: item))
                    .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
                if let detail = detail(for: item) {
                    Text(detail)
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if case .codeThread(let th, _) = item {
                let status = state.codeVisualStatus(of: th)
                if status == .running {
                    MorphRunningDots(dotSize: 2.2, spacing: 1.8)
                        .frame(width: 12, height: 12)
                } else if status.needsAttention {
                    MorphCodeStatusDot(status, size: 7)
                }
            }
            if isHighlighted {
                Image(systemName: "return")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgQuaternary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                .fill(isHighlighted ? AnymorphColor.bgSurface : .clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous))
    }

    private func icon(for item: PaletteItem) -> String {
        switch item {
        case .codeAction(let a): return a.icon
        case .codeThread: return "terminal"
        case .codeProject: return "folder"
        case .codeMessage: return "text.bubble"
        }
    }

    private func title(for item: PaletteItem) -> String {
        switch item {
        case .codeAction(let a): return a.title
        case .codeThread(let th, _): return th.title
        case .codeProject(let p): return p.name
        case .codeMessage(let hit):
            return state.codeThreads.first { $0.id == hit.threadId }?.title ?? hit.title
        }
    }

    private func detail(for item: PaletteItem) -> String? {
        switch item {
        case .codeAction(let a): return a.detail
        case .codeThread(let th, let proj):
            let br = th.branch.map { " · \($0)" } ?? ""
            return "\(proj)\(br)"
        case .codeProject(let p): return p.workspacePath
        case .codeMessage(let hit):
            let snippet = hit.snippet.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return snippet.isEmpty ? "Thread message" : snippet
        }
    }

    private func run(_ item: PaletteItem?) {
        guard let item else { return }
        dismiss()
        switch item {
        case .codeAction(let action):
            if action == .harnessSettings {
                state.openSettings(.harness)
                return
            }
            switch action {
            case .newThread:
                state.startNewCodeThreadHere()
            case .sideChat:
                Task { await state.showCodeSideChat() }
            case .openChanges:
                state.codeInspectorSection = .changes
                state.isCodeInspectorPresented = true
            case .openTerminal:
                state.codeInspectorSection = .terminal
                state.isCodeInspectorPresented = true
            case .openPreview:
                state.codeInspectorSection = .preview
                state.isCodeInspectorPresented = true
            case .forkThread:
                if let tid = state.selectedCodeThreadId {
                    Task { await state.forkCodeThread(threadId: tid) }
                }
            case .cycleMode:
                state.cycleCodeAccessMode()
            case .compact:
                if let tid = state.selectedCodeThread?.id {
                    Task { await state.compactCodeThread(threadId: tid) }
                } else {
                    state.showInfo(L("Open a thread first to compact its context."))
                }
            case .findInThread:
                state.isCodeThreadFindPresented = true
            case .importCLISession:
                state.isSidebarVisible = true
                Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    state.isCLISessionImportSheetPresented = true
                }
            case .openArchive:
                state.isSidebarVisible = true
                Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    state.isCodeArchivePresented = true
                }
            case .harnessSettings:
                break
            }
        case .codeThread(let th, _):
            Task { await state.selectCodeThread(th) }
        case .codeMessage(let hit):
            if let th = state.codeThreads.first(where: { $0.id == hit.threadId }) {
                Task { await state.selectCodeThread(th) }
            }
        case .codeProject(let proj):
            if let th = state.codeThreads.first(where: { $0.projectId == proj.id && !$0.isSideChat && $0.isActiveForTriage() }) {
                Task { await state.selectCodeThread(th) }
            } else {
                state.startNewCodeThread(projectId: proj.id)
            }
        }
    }
}
