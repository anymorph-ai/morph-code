import SwiftUI
import MorphCore

/// ⌘K: quick jump across Morph Code threads, FTS5 message search, projects, and quick actions.
/// Results come from local memory + SQLite search index, cached off `body` so arrow navigation never re-queries SQLite.
public struct CommandPaletteView: View {
    @Bindable var state: MorphAppState
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var highlighted = 0
    @State private var resultPosition = ScrollPosition(idType: String.self)
    @State private var sqliteSnapshot = SQLiteSearchSnapshot()
    @State private var catalogSnapshot = CatalogSearchSnapshot()
    @State private var cachedRows: [PaletteRowModel] = []
    @FocusState private var searchFocused: Bool

    private struct SQLiteSearchSnapshot {
        var query: String = ""
        var codeHits: [CodeSearchHit] = []
        var revision: Int = 0
    }

    private struct CatalogSearchSnapshot: Sendable {
        var query: String = ""
        var codeMatches: [CodeCatalogSearchMatch] = []
        var revision: Int = 0
    }

    private struct CatalogSearchKey: Equatable {
        let query: String
        let shortcutsOnly: Bool
        let codeCount: Int
    }

    private struct PaletteRowModel: Identifiable, Equatable {
        enum LeadingIcon: Equatable {
            case system(String)
            case project(CodeProjectAppearance)
        }

        enum TrailingBadge: Equatable {
            case none
            case running
            case attention(CodeThreadVisualStatus)
        }

        let id: String
        let item: PaletteItem
        let heading: String?
        let isFirstHeading: Bool
        let icon: LeadingIcon
        let title: String
        let detail: String?
        let shortcut: String?
        let badge: TrailingBadge

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id
                && lhs.heading == rhs.heading
                && lhs.isFirstHeading == rhs.isFirstHeading
                && lhs.icon == rhs.icon
                && lhs.title == rhs.title
                && lhs.detail == rhs.detail
                && lhs.shortcut == rhs.shortcut
                && lhs.badge == rhs.badge
        }
    }

    private struct PaletteRowView: View, Equatable {
        let model: PaletteRowModel
        let isHighlighted: Bool

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.model == rhs.model && lhs.isHighlighted == rhs.isHighlighted
        }

        var body: some View {
            HStack(spacing: 10) {
                Group {
                    switch model.icon {
                    case .project(let appearance):
                        CodeProjectIconView(appearance: appearance, size: 15)
                    case .system(let symbol):
                        Image(systemName: symbol)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(AnymorphColor.fgSecondary)
                    }
                }
                .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 1) {
                    Text(model.title)
                        .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                        .lineLimit(1)
                    if let detail = model.detail {
                        Text(detail)
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                switch model.badge {
                case .none:
                    EmptyView()
                case .running:
                    MorphAntigravityDots(dotSize: 2.2, spacing: 1.8)
                        .frame(width: 12, height: 12)
                case .attention(let status):
                    MorphCodeStatusDot(status, size: 7)
                }
                if let shortcut = model.shortcut {
                    Text(shortcut)
                        .anymorphText(.callout, weight: .base, color: AnymorphColor.fgSecondary)
                } else if isHighlighted {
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
    }

    public init(state: MorphAppState) {
        self.state = state
    }

    enum CodeQuickAction: String, CaseIterable {
        case newThread
        case focusComposer, archiveThread, unarchiveThread, renameThread, copyLink
        case previousThread, nextThread, nextAttention
        case overview
        case sideChat
        case openChanges
        case openTerminal
        case newTerminalTab
        case openFiles
        case searchFiles
        case reopenClosedTab
        case toggleFullView
        case forkThread
        case cycleMode
        case compact
        case findInThread
        case harnessSettings
        case importCLISession
        case openPreview
        case snoozeThread
        case openArchive

        static var available: [CodeQuickAction] {
            allCases
        }

        private struct SearchEntry: Sendable {
            let title: String
            let detail: String
            let shortcut: String?
            let lowerTitle: String
            let lowerDetail: String
            let lowerShortcut: String?
        }

        private final class SearchTableCache: @unchecked Sendable {
            static let shared = SearchTableCache()
            private let lock = NSLock()
            private var tablesByLanguage: [String: [CodeQuickAction: SearchEntry]] = [:]

            func entry(for action: CodeQuickAction, languageCode: String) -> SearchEntry {
                lock.lock()
                if let existing = tablesByLanguage[languageCode]?[action] {
                    lock.unlock()
                    return existing
                }
                lock.unlock()

                var table: [CodeQuickAction: SearchEntry] = [:]
                table.reserveCapacity(CodeQuickAction.allCases.count)
                for item in CodeQuickAction.allCases {
                    let resolvedTitle = item.computeTitle()
                    let resolvedDetail = item.computeDetail()
                    let resolvedShortcut = item.shortcut
                    table[item] = SearchEntry(
                        title: resolvedTitle,
                        detail: resolvedDetail,
                        shortcut: resolvedShortcut,
                        lowerTitle: resolvedTitle.lowercased(),
                        lowerDetail: resolvedDetail.lowercased(),
                        lowerShortcut: resolvedShortcut?.lowercased()
                    )
                }

                lock.lock()
                tablesByLanguage[languageCode] = table
                let result = table[action]!
                lock.unlock()
                return result
            }
        }

        private var cachedEntry: SearchEntry {
            SearchTableCache.shared.entry(for: self, languageCode: MorphLocalization.activeCode)
        }

        var title: String { cachedEntry.title }

        private func computeTitle() -> String {
            switch self {
            case .newThread: return L("Create New Thread")
            case .focusComposer: return L("Focus Message Input")
            case .archiveThread: return L("Archive Current Thread")
            case .unarchiveThread: return L("Unarchive Thread")
            case .renameThread: return L("Rename Thread…")
            case .copyLink: return L("Copy Thread Link")
            case .previousThread: return L("Previous Thread")
            case .nextThread: return L("Next Thread")
            case .nextAttention: return L("Next Thread Needing Attention__v2")
            case .overview: return L("Open Overview")
            case .sideChat: return L("Open Side Chat")
            case .openChanges: return L("Open Changes (Git Diff)__v2")
            case .openTerminal: return L("Open Interactive Terminal__v2")
            case .newTerminalTab: return L("New Terminal Tab")
            case .openFiles: return L("Open File Tree")
            case .searchFiles: return L("Search Files…")
            case .reopenClosedTab: return L("Reopen Closed Tab")
            case .toggleFullView: return L("Toggle Full View")
            case .forkThread: return L("Fork into New Thread")
            case .cycleMode: return L("Switch Permission Mode (Default / Plan / Full)")
            case .compact: return L("Compact Context (/compact)")
            case .findInThread: return shortcut == nil ? L("Find in Thread (⌘F)") : L("Find in Thread")
            case .harnessSettings: return L("Open Code Settings")
            case .importCLISession: return L("Import Local CLI Sessions (Claude Code / Codex)")
            case .openPreview: return L("Open Web Preview__v2")
            case .snoozeThread: return L("Snooze Current Thread…")
            case .openArchive: return L("Open Morph Code Archive")
            }
        }

        var shortcut: String? {
            switch self {
            case .newThread: return "⌘N"
            case .focusComposer: return "⌥⌘I"
            case .archiveThread, .unarchiveThread: return "⌘E  /  ⇧⌘A"
            case .renameThread: return "⌥⌘R"
            case .copyLink: return "⌥⌘L"
            case .previousThread: return "⌥⌘←"
            case .nextThread: return "⌥⌘→"
            case .nextAttention: return "⌥⌘A"
            case .snoozeThread: return "⌃⌘S"
            case .findInThread: return "⌘F"
            case .sideChat: return "⌥⌘S"
            case .overview: return "⌥⌘O"
            case .openChanges: return "⌃⇧G"
            case .openTerminal: return "⌃`"
            case .openFiles: return "⇧⌘E"
            case .searchFiles: return "⌘P"
            case .reopenClosedTab: return "⇧⌘T"
            case .toggleFullView: return "⇧⌘F"
            case .importCLISession: return "⇧⌘I"
            case .openPreview: return "⌘T"
            default: return nil
            }
        }

        func matches(_ query: String) -> Bool {
            if query.isEmpty { return true }
            let entry = cachedEntry
            if entry.lowerTitle.contains(query)
                || entry.lowerDetail.contains(query)
                || entry.lowerShortcut?.contains(query) == true {
                return true
            }
            switch self {
            case .archiveThread: return "archive 아카이브 보관".contains(query)
            case .unarchiveThread: return "unarchive 아카이브 해제 복원".contains(query)
            case .focusComposer: return "focus composer input 포커스 입력창 채팅".contains(query)
            default: return false
            }
        }

        var detail: String { cachedEntry.detail }

        private func computeDetail() -> String {
            switch self {
            case .newThread: return "⌘N · Morph Code"
            case .focusComposer, .archiveThread, .unarchiveThread, .renameThread, .copyLink,
                 .previousThread, .nextThread, .nextAttention: return ""
            case .overview: return L("⌥⌘O · Show side chats of this thread")
            case .sideChat: return L("⌥⌘S · Ask about the thread without interrupting it")
            case .openChanges: return L("⌃⇧G · Diff · Stage · Commit")
            case .openTerminal: return L("⌃` · PTY Shell")
            case .newTerminalTab: return L("Another shell in its own tab")
            case .openFiles: return L("⇧⌘E · Browse the project's files")
            case .searchFiles: return L("⌘P · Open a project file in a tab")
            case .reopenClosedTab: return L("⇧⌘T · Right panel")
            case .toggleFullView: return L("⇧⌘F · Tabs cover the thread")
            case .forkThread: return "Morph Code"
            case .cycleMode: return "⇧Tab · Morph Code"
            case .compact: return L("Summarize thread to free up context · Morph Code")
            case .findInThread: return L("⌘F · Find in current thread")
            case .harnessSettings: return L("MCP Servers · AGENTS.md · Permissions")
            case .importCLISession: return L("⌘⇧I · Import a CLI session from this Mac as a thread")
            case .openPreview: return L("⌘T · Preview local dev server")
            case .snoozeThread: return L("⌃⌘S · Hide until a wake time · Morph Code")
            case .openArchive: return L("View and restore archived or snoozed threads · Morph Code")
            }
        }

        var icon: String {
            switch self {
            case .newThread: return "plus.bubble"
            case .focusComposer: return "text.cursor"
            case .archiveThread: return "archivebox"
            case .unarchiveThread: return "tray.and.arrow.up"
            case .renameThread: return "pencil"
            case .copyLink: return "link"
            case .previousThread: return "arrow.left"
            case .nextThread: return "arrow.right"
            case .nextAttention: return "bell"
            case .overview: return "square.grid.2x2"
            case .sideChat: return "bubble.left.and.bubble.right"
            case .openChanges: return "doc.badge.gearshape"
            case .openTerminal: return "terminal"
            case .newTerminalTab: return "plus.rectangle.on.rectangle"
            case .openFiles: return "folder"
            case .searchFiles: return "doc.text.magnifyingglass"
            case .reopenClosedTab: return "arrow.uturn.backward"
            case .toggleFullView: return "arrow.up.left.and.arrow.down.right"
            case .forkThread: return "arrow.triangle.branch"
            case .cycleMode: return "shield"
            case .compact: return "rectangle.compress.vertical"
            case .findInThread: return "text.magnifyingglass"
            case .harnessSettings: return "wrench.and.screwdriver"
            case .importCLISession: return "square.and.arrow.down"
            case .openPreview: return "safari"
            case .snoozeThread: return "moon.zzz"
            case .openArchive: return "archivebox"
            }
        }
    }

    enum PaletteItem: Identifiable {
        case codeAction(CodeQuickAction)
        /// Snoozes the open thread until one of the snooze menu's wake times.
        case codeSnooze(CodeSnoozePreset, thread: CodeThread)
        case codeThread(CodeThread, projectName: String)
        case codeProject(CodeProject)
        case codeMessage(CodeSearchHit)

        var id: String {
            switch self {
            case .codeAction(let a): return "code-act:" + a.rawValue
            case .codeSnooze(let preset, _): return "code-snooze:" + preset.id
            case .codeThread(let th, _): return "code-th:" + th.id
            case .codeProject(let p): return "code-proj:" + p.id
            case .codeMessage(let hit): return "code-msg:" + hit.threadId
            }
        }

        func heading(browsing: Bool) -> String {
            switch self {
            case .codeAction, .codeSnooze: return L("Shortcuts")
            case .codeThread, .codeProject: return browsing ? L("Recent Threads") : "Morph Code"
            case .codeMessage: return L("Morph Code Messages")
            }
        }
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let staticSnoozeVerbs: [String] = [
        "snooze", "later", "나중", "보류", "스누즈", "다시 알림", "다시알림",
    ]

    /// The open thread's wake times, for a query that asks to snooze or names one of them: "snooze", "나중에",
    /// "tomorrow", "내일".
    private func snoozeItems(matching q: String) -> [PaletteItem] {
        guard q.count >= 2, state.codeDestination == .threads,
              let thread = state.selectedCodeThread, !thread.isEffectivelyArchived else { return [] }
        let localizedSnoozed = L("Snoozed").lowercased()
        // Three letters and up, so a short thread search does not fill with wake times.
        let asksToSnooze = q.count >= 3 && (
            localizedSnoozed.contains(q)
                || q.contains(localizedSnoozed)
                || Self.staticSnoozeVerbs.contains { $0.contains(q) || q.contains($0) }
        )
        return CodeSnooze.presets()
            .filter { asksToSnooze || $0.label.lowercased().contains(q) }
            .map { .codeSnooze($0, thread: thread) }
    }

    private var shortcutsOnly: Bool { state.commandPaletteMode == .shortcuts }

    private var availableActions: [CodeQuickAction] {
        let inWorkspace = state.codeDestination == .threads
        let thread = inWorkspace ? state.selectedCodeThread : nil
        return CodeQuickAction.available.filter { action in
            if shortcutsOnly && action.shortcut == nil { return false }
            switch action {
            case .focusComposer: return inWorkspace
            case .archiveThread: return thread?.isEffectivelyArchived == false
            case .unarchiveThread: return thread?.isEffectivelyArchived == true
            case .renameThread, .copyLink: return thread != nil
            case .previousThread, .nextThread: return inWorkspace && !state.listedCodeThreads.isEmpty
            case .nextAttention: return inWorkspace && state.codeAttentionCount > 0
            case .snoozeThread: return !shortcutsOnly || thread?.isEffectivelyArchived == false
            case .findInThread, .overview, .sideChat: return !shortcutsOnly || thread != nil
            default: return true
            }
        }
    }

    private struct ItemsRefreshKey: Equatable {
        let query: String
        let shortcutsOnly: Bool
        let sqliteRev: Int
        let catalogRev: Int
        let codeCount: Int
        let selectedCodeThreadId: String?
    }

    private var itemsRefreshKey: ItemsRefreshKey {
        ItemsRefreshKey(
            query: trimmedQuery,
            shortcutsOnly: shortcutsOnly,
            sqliteRev: sqliteSnapshot.revision,
            catalogRev: catalogSnapshot.revision,
            codeCount: state.listedCodeThreads.count,
            selectedCodeThreadId: state.selectedCodeThreadId
        )
    }

    private var catalogSearchKey: CatalogSearchKey {
        CatalogSearchKey(
            query: shortcutsOnly ? "" : trimmedQuery,
            shortcutsOnly: shortcutsOnly,
            codeCount: state.listedCodeThreads.count
        )
    }

    private func computeItems() -> [PaletteItem] {
        let trimmed = trimmedQuery
        let q = trimmed.lowercased()
        if shortcutsOnly {
            return availableActions.filter { $0.matches(q) }.map(PaletteItem.codeAction)
        }
        let codeIndex = state.codeCatalogIndex

        if q.isEmpty {
            // Keep New Thread first for Return, with recent threads above the long command list.
            // `codeIndex.listedThreads` is already sorted `CodeThread.newestFirst`.
            let commands = availableActions.map { PaletteItem.codeAction($0) }
            var quick = Array(commands.prefix(1))
            var recentAdded = 0
            for th in codeIndex.listedThreads where th.isActiveForTriage() {
                quick.append(.codeThread(th, projectName: codeIndex.projectName(for: th.projectId) ?? L("Project")))
                recentAdded += 1
                if recentAdded >= 5 { break }
            }
            quick.append(contentsOf: commands.dropFirst())
            return quick
        }

        var result: [PaletteItem] = []

        // Background catalog search results (computed off `@MainActor` when fresh for `trimmed`).
        let hasFreshCatalog = catalogSnapshot.query == trimmed
        let codeMatches = hasFreshCatalog ? catalogSnapshot.codeMatches : []

        // Instant lightweight matches (pre-lowercased action table, snooze presets, and folder projects).
        for action in availableActions where action.matches(q) {
            result.append(.codeAction(action))
        }
        result.append(contentsOf: snoozeItems(matching: q))

        // Morph Code threads (from background CodeCatalogIndex search) & instant folder projects.
        var titleMatchedThreadIds = Set<String>()
        for match in codeMatches {
            result.append(.codeThread(match.thread, projectName: match.projectName))
            titleMatchedThreadIds.insert(match.thread.id)
        }
        for proj in state.codeFolderProjects where proj.name.range(of: q, options: .caseInsensitive) != nil
            || proj.workspacePath.range(of: q, options: .caseInsensitive) != nil {
            result.append(.codeProject(proj))
        }

        let hasFreshSQLite = sqliteSnapshot.query == trimmed

        // Morph Code conversation bodies from palette-local SQLite FTS5 results (never mutating shared sidebar hits).
        if hasFreshSQLite {
            var seenMessageThreads = Set<String>()
            var messageItems: [PaletteItem] = []
            for hit in sqliteSnapshot.codeHits where hit.kind == "message" {
                guard let thread = codeIndex.thread(id: hit.threadId),
                      !thread.isSideChat,
                      !titleMatchedThreadIds.contains(hit.threadId),
                      seenMessageThreads.insert(hit.threadId).inserted else { continue }
                messageItems.append(.codeMessage(hit))
                if messageItems.count >= 6 { break }
            }
            result.append(contentsOf: messageItems)
        }

        return Array(result.prefix(24))
    }

    private func buildRowModels(from items: [PaletteItem]) -> [PaletteRowModel] {
        let isBrowsing = trimmedQuery.isEmpty
        var rows: [PaletteRowModel] = []
        rows.reserveCapacity(items.count)
        var previousHeading: String? = nil
        for (index, item) in items.enumerated() {
            let itemHeading = item.heading(browsing: isBrowsing)
            let heading: String? = (index == 0 || previousHeading != itemHeading) ? itemHeading : nil
            previousHeading = itemHeading

            let leadingIcon: PaletteRowModel.LeadingIcon
            if case .codeProject(let proj) = item {
                leadingIcon = .project(state.codeProjectAppearance(for: proj))
            } else {
                leadingIcon = .system(icon(for: item))
            }

            let badge: PaletteRowModel.TrailingBadge
            if case .codeThread(let th, _) = item {
                let status = state.codeVisualStatus(of: th)
                if status == .running {
                    badge = .running
                } else if status.needsAttention {
                    badge = .attention(status)
                } else {
                    badge = .none
                }
            } else {
                badge = .none
            }

            let shortcut: String?
            if case .codeAction(let action) = item {
                shortcut = action.shortcut
            } else {
                shortcut = nil
            }

            rows.append(PaletteRowModel(
                id: item.id,
                item: item,
                heading: heading,
                isFirstHeading: index == 0,
                icon: leadingIcon,
                title: title(for: item),
                detail: detail(for: item),
                shortcut: shortcut,
                badge: badge
            ))
        }
        return rows
    }

    private func rebuildItems() {
        cachedRows = buildRowModels(from: computeItems())
        if highlighted >= cachedRows.count {
            highlighted = max(0, cachedRows.count - 1)
        }
    }

    public var body: some View {
        let currentRows = cachedRows
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                TextField(
                    shortcutsOnly ? L("Search keyboard shortcuts") : L("Search threads, projects, and quick actions"),
                    text: $query
                )
                .textFieldStyle(.plain)
                .font(AnymorphFonts.font(.subhead, weight: .base))
                .foregroundStyle(AnymorphColor.fgPrimary)
                .focused($searchFocused)
                .onSubmit { run(currentRows.indices.contains(highlighted) ? currentRows[highlighted].item : nil) }
                Button {
                    state.commandPaletteMode = shortcutsOnly ? .search : .shortcuts
                    highlighted = 0
                    resultPosition.scrollTo(edge: .top)
                    searchFocused = true
                } label: {
                    Image(systemName: shortcutsOnly ? "keyboard.fill" : "keyboard")
                }
                .morphRound(diameter: 28, isActive: shortcutsOnly)
                .accessibilityLabel(L("Keyboard Shortcuts"))
                .help(L("Keyboard Shortcuts") + " (⌘/)")
                .keyboardShortcut("/", modifiers: .command)
                Text("esc")
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgQuaternary, monospaced: true)
            }
            .padding(.horizontal, 18)
            .frame(height: 54)
            .morphMacFocusPreserveRegion()

            if shortcutsOnly && currentRows.isEmpty {
                AnymorphDivider()
                Text(L("No results found"))
                    .anymorphText(.callout, weight: .base, color: AnymorphColor.fgSecondary)
                    .padding()
            } else if !currentRows.isEmpty {
                AnymorphDivider()
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(currentRows.enumerated()), id: \.element.id) { index, rowModel in
                            if let heading = rowModel.heading {
                                Text(heading)
                                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10)
                                    .padding(.top, rowModel.isFirstHeading ? 2 : 8)
                                    .padding(.bottom, 2)
                            }
                            Button {
                                run(rowModel.item)
                            } label: {
                                PaletteRowView(model: rowModel, isHighlighted: index == highlighted)
                                    .equatable()
                            }
                            .buttonStyle(.morphPlain)
                            .id(rowModel.id)
                            .onHover { inside in
                                if inside && highlighted != index { highlighted = index }
                            }
                        }
                    }
                    .scrollTargetLayout()
                    .padding(8)
                }
                .scrollPosition($resultPosition)
                .frame(maxHeight: 380)
            }
        }
        .frame(width: 600)
        .fixedSize(horizontal: false, vertical: true)
        .focusEffectDisabled()
        .background(AnymorphColor.bgBase)
        .onAppear {
            searchFocused = true
            rebuildItems()
        }
        .onChange(of: itemsRefreshKey) { _, _ in
            rebuildItems()
        }
        .onChange(of: query) { _, newValue in
            let sanitized = ComposerTextMetrics.sanitizedSingleLineQuery(newValue, maxLength: 300)
            if sanitized != newValue {
                query = sanitized
                return
            }
            highlighted = 0
            resultPosition.scrollTo(edge: .top)
        }
        .task(id: catalogSearchKey) {
            let trimmed = catalogSearchKey.query
            guard !catalogSearchKey.shortcutsOnly, !trimmed.isEmpty else {
                if !catalogSnapshot.query.isEmpty {
                    catalogSnapshot = CatalogSearchSnapshot(revision: catalogSnapshot.revision &+ 1)
                }
                return
            }
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled else { return }

            let codeIndex = state.codeCatalogIndex
            let detached = Task.detached(priority: .userInitiated) { () -> CatalogSearchSnapshot? in
                guard !Task.isCancelled else { return nil }
                let codeMatches = codeIndex.search(
                    query: trimmed,
                    includeArchived: false,
                    limit: 8
                )
                guard !Task.isCancelled else { return nil }
                return CatalogSearchSnapshot(
                    query: trimmed,
                    codeMatches: codeMatches,
                    revision: 0
                )
            }
            let computed = await withTaskCancellationHandler {
                await detached.value
            } onCancel: {
                detached.cancel()
            }
            guard !Task.isCancelled, var next = computed, trimmedQuery == trimmed else { return }
            next.revision = catalogSnapshot.revision &+ 1
            catalogSnapshot = next
        }
        .task(id: shortcutsOnly ? "" : trimmedQuery) {
            guard !shortcutsOnly else { return }
            let trimmed = trimmedQuery
            if trimmed.isEmpty {
                if !sqliteSnapshot.query.isEmpty || !sqliteSnapshot.codeHits.isEmpty {
                    sqliteSnapshot = SQLiteSearchSnapshot(revision: sqliteSnapshot.revision &+ 1)
                }
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            for await _ in state.store.searchIndexChanges() {
                guard !Task.isCancelled else { return }
                let codeHits = (try? await state.store.searchCodeAsync(query: trimmed, limit: 30)) ?? []
                guard !Task.isCancelled, trimmedQuery == trimmed else { return }
                sqliteSnapshot = SQLiteSearchSnapshot(
                    query: trimmed,
                    codeHits: codeHits,
                    revision: sqliteSnapshot.revision &+ 1
                )
            }
        }
        .onKeyPress(.downArrow) {
            highlighted = min(highlighted + 1, max(0, currentRows.count - 1))
            if currentRows.indices.contains(highlighted) { resultPosition.scrollTo(id: currentRows[highlighted].id) }
            return .handled
        }
        .onKeyPress(.upArrow) {
            highlighted = max(highlighted - 1, 0)
            if currentRows.indices.contains(highlighted) { resultPosition.scrollTo(id: currentRows[highlighted].id) }
            return .handled
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
    }

    private func icon(for item: PaletteItem) -> String {
        switch item {
        case .codeAction(let a): return a.icon
        case .codeSnooze(let preset, _): return preset.symbol
        case .codeThread: return "terminal"
        case .codeProject: return "folder"
        case .codeMessage: return "text.bubble"
        }
    }

    private func title(for item: PaletteItem) -> String {
        switch item {
        case .codeAction(let a): return a.title
        case .codeSnooze(let preset, _): return L("Snooze: %@", preset.label)
        case .codeThread(let th, _): return th.title
        case .codeProject(let p): return p.name
        case .codeMessage(let hit):
            return state.codeCatalogIndex.thread(id: hit.threadId)?.title ?? hit.title
        }
    }

    private func detail(for item: PaletteItem) -> String? {
        switch item {
        case .codeAction(let a):
            if a == .archiveThread || a == .unarchiveThread { return state.selectedCodeThread?.title }
            return a.shortcut == nil ? a.detail : nil
        case .codeSnooze(let preset, let thread): return "\(preset.detail) · \(thread.title)"
        case .codeThread(let th, let proj):
            let br = th.branch.map { " · \($0)" } ?? ""
            return "Morph Code · \(proj)\(br)"
        case .codeProject(let p): return p.workspacePath
        case .codeMessage(let hit):
            let snippet = hit.snippet.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return snippet.isEmpty ? L("Morph Code Thread") : snippet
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
            case .focusComposer:
                state.focusCodeComposer()
            case .archiveThread, .unarchiveThread, .renameThread, .copyLink:
                guard state.codeDestination == .threads, let thread = state.selectedCodeThread else { return }
                if action == .renameThread {
                    state.codeThreadPendingRename = thread
                } else if action == .copyLink {
                    state.copyCodeThreadDeepLink(id: thread.id)
                } else {
                    Task { await state.archiveCodeThread(id: thread.id, archived: action == .archiveThread) }
                }
            case .previousThread, .nextThread:
                Task { await state.selectAdjacentCodeThread(delta: action == .previousThread ? -1 : 1) }
            case .nextAttention:
                Task { await state.selectNextAttentionCodeThread() }
            case .overview:
                state.showCodeOverview()
            case .sideChat:
                Task { await state.showCodeSideChat() }
            case .openChanges:
                state.showCodeInspectorTab(.changes)
            case .openTerminal:
                state.showCodeInspectorTab(.terminal)
            case .newTerminalTab:
                state.openNewCodeInspectorTab(.terminal)
            case .openFiles:
                state.toggleCodeFileTree()
            case .searchFiles:
                // The quick open shows once ⌘K's own sheet has closed.
                Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    state.presentCodeFileSearch()
                }
            case .reopenClosedTab:
                state.reopenClosedCodeInspectorTab()
            case .toggleFullView:
                state.toggleCodeInspectorFullView()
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
                    state.showInfo(L("Open a thread to compact first."))
                }
            case .findInThread:
                state.presentCodeThreadFind()
            case .importCLISession:
                // The import sheet hangs off the Morph Code sidebar; it opens once ⌘K's own sheet has closed.
                state.isSidebarVisible = true
                Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    state.isCLISessionImportSheetPresented = true
                }
            case .openPreview:
                state.openCodeBrowserTab()
            case .snoozeThread:
                guard state.codeDestination == .threads, let thread = state.selectedCodeThread else {
                    state.showInfo(L("Open a thread to snooze first."))
                    return
                }
                Task {
                    // The wake times open once ⌘K's own sheet has closed.
                    try? await Task.sleep(for: .milliseconds(300))
                    state.openCodeThreadSnoozeMenu()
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
        case .codeSnooze(let preset, let thread):
            Task { await state.snoozeCodeThread(id: thread.id, preset: preset) }
        case .codeThread(let th, _):
            Task { await state.selectCodeThread(th) }
        case .codeMessage(let hit):
            if let th = state.codeThread(id: hit.threadId) {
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
