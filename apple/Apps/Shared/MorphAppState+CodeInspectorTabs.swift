import Foundation
import MorphCore
#if os(macOS)
import AppKit
#endif

/// What a file tab shows when its bytes or text were already in hand when it opened (an attachment, an artifact's
/// preview), kept for this session only.
struct CodeInspectorFileContent {
    let item: MorphFileItem
    let load: (String) async -> Data?
}

// MARK: - Right panel tabs
//
// Morph Code's right panel holds tabs per thread, the way Codex's and Antigravity's side panels do: Changes and Files
// once each, and as many terminals, browsers, side chats and files as the member opens. `codeInspectorTabs` and
// `isCodeInspectorPresented` show the open thread's panel; every change goes to `codeInspectorStore` for that thread
// and is saved locally a moment later. Closing the last tab hides the panel.

extension MorphAppState {
    static var isCodeInspectorPersistenceDisabled: Bool {
        ProcessInfo.processInfo.environment["MORPH_EPHEMERAL_DB"] == "1"
    }

    /// The developer view of the panel (`</>` in its bar), which an empty panel's first tab follows.
    static let developerInspectorDefaultsKey = "morph.code.developerInspector"

    static let maxCodeInspectorFileContents = 32
    /// How many tabs stay mounted besides the one showing, so switching back to a recent terminal or page is instant.
    static let maxMountedCodeInspectorTabs = 4
    /// The width the panel opens at for a file when it was closed, wide enough for a document page.
    static let codeFilePanelPreferredWidth: CGFloat = 560
    static let codeDevServerTabPrefix = "dev-server"
    /// How long a closed terminal tab keeps its shell, for ⇧⌘T.
    static let codeTerminalCloseGrace: Duration = .seconds(30)

    var currentCodeInspectorKey: String {
        CodeInspectorScopeKey.key(forThreadId: selectedCodeThreadId)
    }

    /// The project and thread the open panel's tabs work in: the open thread's, or the new-thread screen's folder.
    var codeInspectorContext: (projectId: String?, threadId: String?) {
        let projectId = selectedCodeThread?.projectId ?? codeNewThreadDraft?.projectId
        return (projectId, selectedCodeThreadId)
    }

    // MARK: Thread state

    func applyCodeInspectorState(forThreadId threadId: String?) {
        let resolved = codeInspectorStore.state(forThreadId: threadId)
        isApplyingCodeInspectorState = true
        defer { isApplyingCodeInspectorState = false }
        assignIfChanged(\.codeInspectorTabs, resolved.tabs)
        assignIfChanged(\.isCodeInspectorPresented, resolved.isPresented)
        if let sideChatId = resolved.tabs.active?.sideChatId, let threadId {
            codeOpenSideChatByParent[threadId] = sideChatId
        }
    }

    /// Writes the open thread's panel into the store, from `codeInspectorTabs` and `isCodeInspectorPresented`.
    func recordCodeInspectorState() {
        guard !isApplyingCodeInspectorState else { return }
        let tabs = codeInspectorTabs
        let presented = isCodeInspectorPresented
        codeInspectorStore.update(forThreadId: selectedCodeThreadId) { state in
            state.tabs = tabs
            state.isPresented = presented
        }
        scheduleCodeInspectorPersistence()
    }

    /// Saves the panels a moment after the last change, so a burst of tab changes writes once.
    func scheduleCodeInspectorPersistence() {
        guard !Self.isCodeInspectorPersistenceDisabled else { return }
        codeInspectorPersistTask?.cancel()
        codeInspectorPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            self.persistCodeInspectorStoreNow()
        }
    }

    func persistCodeInspectorStoreNow() {
        guard !Self.isCodeInspectorPersistenceDisabled else { return }
        codeInspectorPersistTask?.cancel()
        codeInspectorPersistTask = nil
        if let data = codeInspectorStore.encodedForPersistence() {
            UserDefaults.standard.set(data, forKey: Self.savedCodeInspectorThreadStatesKey)
        }
    }

    func migrateCodeInspectorState(fromNewThreadTo threadId: String) {
        guard !threadId.isEmpty else { return }
        codeInspectorStore.migrateNewThread(to: threadId)
        scheduleCodeInspectorPersistence()
    }

    func restoreCodeInspectorState(fromFailedDraftThread threadId: String) {
        guard !threadId.isEmpty else { return }
        codeInspectorStore.restoreFailedDraftThread(from: threadId)
        scheduleCodeInspectorPersistence()
    }

    /// Forgets a deleted thread's panel, stopping its terminals.
    func removeCodeInspectorState(forThreadId threadId: String) {
        let tabs = codeInspectorStore.state(forThreadId: threadId).tabs
        let closed = tabs.tabs + tabs.recentlyClosed.map(\.tab)
        releaseResources(ofClosedCodeInspectorTabs: closed, projectId: nil, threadId: threadId, immediately: true)
        codeInspectorStore.remove(forThreadId: threadId)
        scheduleCodeInspectorPersistence()
    }

    func clearAllCodeInspectorStates(clearPersisted: Bool) {
        codeInspectorStore.clearAll()
        resetCodeInspectorEphemeralContent()
        applyCodeInspectorState(forThreadId: selectedCodeThreadId)
        if clearPersisted, !Self.isCodeInspectorPersistenceDisabled {
            codeInspectorPersistTask?.cancel()
            UserDefaults.standard.removeObject(forKey: Self.savedCodeInspectorThreadStatesKey)
        }
    }

    /// Drops the pages and in-hand files the tabs hold when the workspace resets. The tabs stay.
    func resetCodeInspectorEphemeralContent() {
        codeBrowserModels.removeAll()
        codeInspectorFileContent.removeAll()
        codeInspectorFileContentOrder.removeAll()
    }

    // MARK: Changing the open thread's tabs

    /// Changes the open thread's tabs, storing them only when something changed.
    @discardableResult
    func mutateCodeInspectorTabs<Result>(_ body: (inout CodeInspectorTabList) -> Result) -> Result {
        var tabs = codeInspectorTabs
        let result = body(&tabs)
        assignIfChanged(\.codeInspectorTabs, tabs)
        return result
    }

    /// Changes a thread's tabs, whether or not it is the open one (an answer that comes back after the member moved on).
    @discardableResult
    func mutateCodeInspectorTabs<Result>(forThreadId threadId: String?, _ body: (inout CodeInspectorTabList) -> Result) -> Result {
        if threadId == selectedCodeThreadId {
            return mutateCodeInspectorTabs(body)
        }
        let result = codeInspectorStore.update(forThreadId: threadId) { body(&$0.tabs) }
        scheduleCodeInspectorPersistence()
        return result
    }

    /// Shows the panel. A panel with no tabs shows its New Tab launcher and opens none on its own, as Codex's and
    /// Antigravity's side panels do.
    public func presentCodeInspector() {
        assignIfChanged(\.isCodeInspectorPresented, true)
    }

    /// ⌘J, ⌥⌘B: shows or hides the panel: the tab shown last, or the New Tab launcher.
    public func toggleCodeInspector() {
        if isCodeInspectorPresented {
            isCodeInspectorPresented = false
        } else {
            presentCodeInspector()
        }
    }

    /// Whether the panel shows its New Tab launcher: open with no tabs or on the New Tab tab.
    public var isCodeInspectorShowingLauncher: Bool {
        isCodeInspectorPresented && (codeInspectorTabs.isEmpty || codeInspectorTabs.active?.kind == .launcher)
    }

    /// Opens or focuses the right panel's New Tab launcher tab beside existing tabs.
    public func openCodeInspectorLauncherTab() {
        appMode = .code
        if codeInspectorTabs.isEmpty {
            presentCodeInspector()
            return
        }
        openCodeInspectorTab(.launcher())
    }

    /// Opens a tab, or brings forward the one showing the same thing, and shows the panel.
    @discardableResult
    public func openCodeInspectorTab(_ tab: CodeInspectorTab, activate: Bool = true, present: Bool = true) -> String {
        appMode = .code
        let id = mutateCodeInspectorTabs { $0.open(tab, activate: activate) }
        if present {
            presentCodeInspector()
        }
        noteCodeInspectorTabShown()
        return id
    }

    /// Opens a new tab of a kind from the launcher. Changes and Files come forward when already open.
    public func openNewCodeInspectorTab(_ kind: CodeInspectorTabKind) {
        switch kind {
        case .launcher:
            openCodeInspectorLauncherTab()
        case .sideChat:
            #if os(macOS)
            Task { await showCodeSideChat(newChat: true) }
            #endif
        default:
            openCodeInspectorTab(CodeInspectorTab.make(kind, in: codeInspectorTabs))
        }
    }

    /// Shows a kind of tab: the one shown last, or a new one. ⌃⇧G and the inspector's menu items open the panel this way.
    public func showCodeInspectorTab(_ kind: CodeInspectorTabKind) {
        switch kind {
        case .sideChat:
            #if os(macOS)
            Task { await showCodeSideChat() }
            #endif
        case .file:
            if let file = codeInspectorTabs.mostRecent(.file) {
                appMode = .code
                activateCodeInspectorTab(file.id)
                presentCodeInspector()
            }
        default:
            if let existing = codeInspectorTabs.mostRecent(kind) {
                appMode = .code
                activateCodeInspectorTab(existing.id)
                presentCodeInspector()
            } else {
                openCodeInspectorTab(CodeInspectorTab.make(kind, in: codeInspectorTabs))
            }
        }
    }

    /// ⌃` and ⇧⌘E: shows a kind of tab, or hides the panel while that kind shows.
    public func toggleCodeInspectorTab(_ kind: CodeInspectorTabKind) {
        if appMode == .code, isCodeInspectorPresented, codeInspectorTabs.active?.kind == kind {
            isCodeInspectorPresented = false
        } else {
            showCodeInspectorTab(kind)
        }
    }

    /// ⇧⌘E: the Files tab on the project's tree, as Codex's file tree.
    public func toggleCodeFileTree() {
        let showing = appMode == .code && isCodeInspectorPresented && codeInspectorTabs.active?.kind == .files
        toggleCodeInspectorTab(.files)
        if !showing {
            codeInspectorFileTreeRequest &+= 1
        }
    }

    /// ⌘P: finds a file of the open project to open in a tab.
    public func presentCodeFileSearch() {
        appMode = .code
        guard codeInspectorContext.projectId != nil else {
            showInfo(L("Select a project to view files."))
            return
        }
        isCodeFileSearchPresented = true
    }

    public func activateCodeInspectorTab(_ id: String) {
        mutateCodeInspectorTabs { $0.activate(id) }
        noteCodeInspectorTabShown()
    }

    /// ⌃Tab, ⌃⇧Tab, ⇧⌘], ⇧⌘[.
    public func selectAdjacentCodeInspectorTab(_ delta: Int) {
        guard codeInspectorTabs.count > 1 else { return }
        mutateCodeInspectorTabs { $0.selectAdjacent(delta) }
        noteCodeInspectorTabShown()
    }

    public func moveCodeInspectorTab(_ id: String, to index: Int) {
        mutateCodeInspectorTabs { $0.move(id, to: index) }
    }

    public func setCodeInspectorTabPinned(_ pinned: Bool, id: String) {
        mutateCodeInspectorTabs { $0.setPinned(pinned, for: id) }
    }

    /// Keeps a preview file tab when the next preview opens (double-clicking it, as in Antigravity).
    public func keepCodeInspectorTab(_ id: String) {
        mutateCodeInspectorTabs { $0.keep(id) }
    }

    public func updateCodeInspectorTab(_ id: String, _ body: (inout CodeInspectorTab) -> Void) {
        mutateCodeInspectorTabs { $0.update(id, body) }
    }

    // MARK: Closing

    public func closeCodeInspectorTab(_ id: String) {
        guard let closed = mutateCodeInspectorTabs({ $0.close(id) }) else { return }
        finishClosingCodeInspectorTabs([closed])
    }

    /// ⌘W: closes the tab showing, or on the New Tab launcher the panel itself. Returns whether the panel closed.
    @discardableResult
    public func closeActiveCodeInspectorTab() -> Bool {
        guard let id = codeInspectorTabs.activeId else {
            guard isCodeInspectorPresented else { return false }
            isCodeInspectorPresented = false
            codeInspectorLayout = .split
            return true
        }
        closeCodeInspectorTab(id)
        return !isCodeInspectorPresented
    }

    /// ⌥⌘W: closes the unpinned tabs other than `id`, the tab showing by default.
    public func closeOtherCodeInspectorTabs(keeping id: String? = nil) {
        guard let keep = id ?? codeInspectorTabs.activeId else { return }
        let closed = mutateCodeInspectorTabs { $0.closeOthers(keeping: keep) }
        finishClosingCodeInspectorTabs(closed)
    }

    public func closeCodeInspectorTabsToRight(of id: String) {
        let closed = mutateCodeInspectorTabs { $0.closeToRight(of: id) }
        finishClosingCodeInspectorTabs(closed)
    }

    public func closeAllCodeInspectorTabs() {
        let closed = mutateCodeInspectorTabs { $0.closeAll() }
        finishClosingCodeInspectorTabs(closed)
        // Pinned tabs stay through Close All; the panel hides with them.
        if !codeInspectorTabs.isEmpty {
            isCodeInspectorPresented = false
        }
    }

    /// ⇧⌘T: opens the tab closed last again, where it was.
    public func reopenClosedCodeInspectorTab() {
        guard mutateCodeInspectorTabs({ $0.reopenClosed() }) != nil else { return }
        appMode = .code
        presentCodeInspector()
        noteCodeInspectorTabShown()
    }

    public var canReopenClosedCodeInspectorTab: Bool {
        !codeInspectorTabs.recentlyClosed.isEmpty
    }

    private func finishClosingCodeInspectorTabs(_ closed: [CodeInspectorTab]) {
        guard !closed.isEmpty else { return }
        let context = codeInspectorContext
        releaseResources(ofClosedCodeInspectorTabs: closed, projectId: context.projectId, threadId: context.threadId)
        if codeInspectorTabs.isEmpty {
            isCodeInspectorPresented = false
            codeInspectorLayout = .split
        }
        noteCodeInspectorTabShown()
    }

    /// Stops a closed terminal's shell and lets go of a closed browser's page. A terminal closed from its tab keeps its
    /// shell for a short while, so ⇧⌘T brings it back as it was; a deleted thread's terminals stop at once.
    func releaseResources(
        ofClosedCodeInspectorTabs closed: [CodeInspectorTab],
        projectId: String?,
        threadId: String?,
        immediately: Bool = false
    ) {
        for tab in closed {
            switch tab.kind {
            case .terminal:
                let keys = codeTerminalSessionKeys(forTabId: tab.id, projectId: projectId, threadId: threadId)
                guard !keys.isEmpty else { continue }
                let tabId = tab.id
                Task { @MainActor [weak self] in
                    if !immediately {
                        try? await Task.sleep(for: Self.codeTerminalCloseGrace)
                    }
                    guard let self else { return }
                    // Reopened in the meantime: the shell goes on.
                    if !immediately, self.codeInspectorStore.locate(tabId: tabId) != nil || self.codeInspectorTabs.tab(tabId) != nil {
                        return
                    }
                    for key in keys {
                        let sessionProject = self.codeTerminalSessions[key]?.projectId ?? projectId
                        self.codeTerminalSplitKeyByPrimary.removeValue(forKey: key)
                        if let sessionProject {
                            await self.closeCodeTerminalSession(sessionKey: key, projectId: sessionProject)
                        }
                    }
                }
            case .browser:
                releaseCodeBrowserModel(tabId: tab.id)
            default:
                break
            }
        }
    }

    // MARK: Layout

    /// ⇧⌘B: split view, full view, hidden tabs, as Codex cycles its workspace layout.
    public func cycleCodeInspectorLayout() {
        appMode = .code
        let next = CodeInspectorLayoutState(layout: codeInspectorLayout, isPresented: isCodeInspectorPresented).cycled()
        applyCodeInspectorLayout(next)
    }

    /// ⇧⌘F: in and out of full view, where the tabs cover the conversation.
    public func toggleCodeInspectorFullView() {
        appMode = .code
        let next = CodeInspectorLayoutState(layout: codeInspectorLayout, isPresented: isCodeInspectorPresented).togglingFullView()
        applyCodeInspectorLayout(next)
    }

    private func applyCodeInspectorLayout(_ next: CodeInspectorLayoutState) {
        assignIfChanged(\.codeInspectorLayout, next.layout)
        if next.isPresented {
            presentCodeInspector()
        } else {
            isCodeInspectorPresented = false
        }
    }

    /// Whether the panel covers the conversation now, its tabs or its New Tab launcher. iPhone and iPad keep the panel
    /// beside it or as a sheet.
    public var isCodeInspectorFullView: Bool {
        #if os(macOS)
        appMode == .code && isCodeInspectorPresented && codeInspectorLayout == .full
        #else
        false
        #endif
    }

    // MARK: Titles

    /// The name a tab shows in the strip.
    public func codeInspectorTabTitle(_ tab: CodeInspectorTab, developerView: Bool) -> String {
        switch tab.kind {
        case .changes:
            return developerView ? tab.kind.title : L("PR · Release")
        case .files:
            return developerView ? tab.kind.title : L("Artifacts")
        case .terminal:
            if let title = tab.title, !title.isEmpty { return title }
            let ordinal = tab.ordinal ?? 1
            return ordinal <= 1 ? L("Terminal") : L("Terminal %@", ordinal)
        case .browser:
            if let title = tab.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                return title
            }
            if let url = tab.url.flatMap(URL.init(string:)), let host = url.host() {
                return url.port.map { "\(host):\($0)" } ?? host
            }
            let ordinal = tab.ordinal ?? 1
            return ordinal <= 1 ? L("Preview__v2") : "\(L("Preview__v2")) \(ordinal)"
        case .sideChat:
            guard let id = tab.sideChatId, let side = codeThread(id: id) else {
                return L("Side Chat")
            }
            return Self.isUnaskedSideChat(side) ? L("New Side Chat") : side.title
        case .subagent:
            if let role = tab.subagentRole?.trimmingCharacters(in: .whitespacesAndNewlines), !role.isEmpty {
                return role
            }
            if let id = tab.subagentThreadId {
                let subBox = codeSubagentBox(for: id)
                if let thread = subBox.thread {
                    if let role = thread.subagentRole?.trimmingCharacters(in: .whitespacesAndNewlines), !role.isEmpty {
                        return role
                    }
                    let t = thread.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { return t }
                }
                if let role = subBox.meta?.role?.trimmingCharacters(in: .whitespacesAndNewlines), !role.isEmpty {
                    return role
                }
            }
            if let title = tab.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                return title
            }
            return L("Subagent")
        case .file:
            return tab.file?.name ?? tab.kind.title
        case .launcher:
            return tab.kind.title
        }
    }

    // MARK: Subagents

    /// Opens a subagent's read-only thread in a right inspector tab, or activates its existing tab.
    @discardableResult
    public func openCodeSubagentTab(block: CodeTurnBlock, parentThreadId: String?) -> String {
        let subThreadId = block.subagentThreadId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyThreadId = (subThreadId?.isEmpty == false) ? subThreadId : nil
        let toolCallId = block.toolCallId ?? block.id
        let role = block.subagentRole?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyRole = (role?.isEmpty == false) ? role : nil
        let title = block.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyTitle = (title?.isEmpty == false) ? title : nil
        let model = block.subagentModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyModel = (model?.isEmpty == false) ? model : nil

        if let subId = nonEmptyThreadId, let parentThreadId, isLocalCodeThread(parentThreadId) {
            localThreadIds.insert(subId)
        }
        syncSubagentTabMeta(from: [block], parentThreadId: parentThreadId ?? "")
        if !isCodeInspectorPresented, codeInspectorWidth < 460 {
            codeInspectorWidth = 480
        }
        let tab = CodeInspectorTab.subagent(
            threadId: nonEmptyThreadId,
            toolCallId: toolCallId,
            role: nonEmptyRole,
            title: nonEmptyTitle,
            model: nonEmptyModel,
            effort: block.subagentEffort
        )
        let tabId = openCodeInspectorTab(tab)
        if let subId = nonEmptyThreadId {
            let runningHint = block.isRunning || block.subagentStatus == "running"
            Task { @MainActor [weak self] in
                await self?.attachCodeSubagentThread(
                    threadId: subId,
                    parentThreadId: parentThreadId,
                    isRunningHint: runningHint
                )
            }
        }
        return tabId
    }

    /// Loads a subagent child thread's messages and subscribes to its live SSE stream while running.
    /// Skips forced network reloads when the subagent thread is already terminal (`idle`/`error`) and cached.
    public func attachCodeSubagentThread(
        threadId: String,
        parentThreadId: String?,
        isRunningHint: Bool = false
    ) async {
        let isLocal = parentThreadId.map { isLocalCodeThread($0) } ?? isLocalCodeThread(threadId)
        if isLocal {
            localThreadIds.insert(threadId)
        }
        let existingThread = codeSubagentThreadsById[threadId]
        let isKnownTerminal = existingThread != nil
            && existingThread?.status != "running"
            && codeLiveRuns[threadId] == nil
        let existingMessages = codeMessagesByThread[threadId] ?? []
        let hasAssistantReply = existingMessages.contains { $0.role == "assistant" }
        if !(isKnownTerminal && hasAssistantReply) {
            await loadCodeMessages(threadId: threadId, force: !hasAssistantReply || isRunningHint || existingThread?.status == "running")
        }
        let thread = codeSubagentThreadsById[threadId]
        let isRunning = thread?.status == "running" || (thread == nil && isRunningHint)
        if isRunning {
            codeLiveRunIsLocal[threadId] = isLocal
            if codeLiveRuns[threadId] == nil {
                codeLiveRuns[threadId] = CodeLiveRun(threadId: threadId)
            }
            followCodeThread(threadId)
        }
        if let thread {
            syncSubagentTabMeta(forSubagentThread: thread)
        }
    }

    /// Locates the parent turn's subagent block (and its legacy child steps) matching an open subagent tab.
    func codeSubagentBlockMatch(
        for tab: CodeInspectorTab,
        in parentThreadId: String?
    ) -> (block: CodeTurnBlock, children: [CodeTurnBlock])? {
        guard let parentThreadId else { return nil }
        func match(in blocks: [CodeTurnBlock]) -> (block: CodeTurnBlock, children: [CodeTurnBlock])? {
            let matched = blocks.last { blk in
                if let tid = tab.subagentThreadId, !tid.isEmpty, blk.subagentThreadId == tid {
                    return true
                }
                if let cid = tab.subagentToolCallId, !cid.isEmpty, (blk.toolCallId == cid || blk.id == cid) {
                    return true
                }
                return false
            }
            guard let block = matched else { return nil }
            let children: [CodeTurnBlock]
            if let callId = block.toolCallId {
                children = blocks.filter { $0.parentToolCallId == callId }
            } else {
                children = []
            }
            return (block, children)
        }
        if let liveBlocks = codeLiveRuns[parentThreadId]?.entries, let found = match(in: liveBlocks) {
            return found
        }
        if let messages = codeMessagesByThread[parentThreadId] {
            for message in messages.reversed() {
                if let blocks = message.blocks, let found = match(in: blocks) {
                    return found
                }
            }
        }
        return nil
    }

    /// Whether a subagent inspector tab is currently running, resolved in O(1) from per-subagent
    /// `CodeSubagentBox` / `CodeThreadBox` so tab strips never subscribe to 30fps live runs or global subagent dicts.
    func isCodeSubagentTabRunning(_ tab: CodeInspectorTab, parentThreadId: String?) -> Bool {
        _ = parentThreadId
        if let subId = tab.subagentThreadId, !subId.isEmpty {
            let subBox = codeSubagentBox(for: subId)
            if codeThreadBox(for: subId).hasLiveRun || subBox.thread?.status == "running" {
                return true
            }
            if let meta = subBox.meta {
                return meta.isRunning
            }
        }
        if let callId = tab.subagentToolCallId, !callId.isEmpty,
           let meta = codeSubagentBox(for: callId).meta {
            return meta.isRunning
        }
        return false
    }

    // MARK: Terminals

    /// The shell a terminal tab runs: one per tab, in the thread's worktree or the project folder.
    func codeTerminalSessionKey(forTabId tabId: String, projectId: String, threadId: String?) -> String {
        "\(codeTerminalKey(projectId: projectId, threadId: threadId))#\(tabId)"
    }

    /// A terminal tab's shell and its split pane.
    private func codeTerminalSessionKeys(forTabId tabId: String, projectId: String?, threadId: String?) -> [String] {
        var keys: [String] = []
        if let projectId {
            keys.append(codeTerminalSessionKey(forTabId: tabId, projectId: projectId, threadId: threadId))
        } else {
            // A deleted thread's project may be gone: its tab ids are its own.
            keys = codeTerminalSessions.keys.filter { $0.hasSuffix("#\(tabId)") }
        }
        return keys.flatMap { key in [key] + (codeTerminalSplitKeyByPrimary[key].map { [$0] } ?? []) }
    }

    /// The open thread's dev server tab, which the preview's Dev Server button runs the project's dev script in.
    var codeDevServerTab: CodeInspectorTab? {
        codeInspectorTabs.tabs.first { $0.kind == .terminal && $0.id.hasPrefix(Self.codeDevServerTabPrefix) }
    }

    /// Opens the dev server tab behind the one showing and returns its id.
    @discardableResult
    func openCodeDevServerTab() -> String {
        if let existing = codeDevServerTab {
            return existing.id
        }
        var tab = CodeInspectorTab.terminal(
            ordinal: codeInspectorTabs.nextOrdinal(for: .terminal),
            id: CodeInspectorTab.newId(Self.codeDevServerTabPrefix)
        )
        tab.title = L("Dev Server__v2")
        return openCodeInspectorTab(tab, activate: false)
    }

    // MARK: Browsers

    /// Shows a page in a browser tab: the one shown last unless `newTab`, or a new one.
    public func openCodeBrowserTab(url: String? = nil, newTab: Bool = false) {
        if !newTab, let existing = codeInspectorTabs.mostRecent(.browser) {
            if let url {
                updateCodeInspectorTab(existing.id) { $0.url = url; $0.title = nil }
            }
            openCodeInspectorTab(existing)
            return
        }
        openCodeInspectorTab(.browser(url: url, ordinal: codeInspectorTabs.nextOrdinal(for: .browser)))
    }

    /// The page a browser tab shows: its address, history and tools. The web view itself lives while the tab is
    /// mounted in the panel; a tab mounted again loads its address again.
    func codeBrowserModel(forTabId tabId: String) -> MorphWebPreviewModel {
        if let model = codeBrowserModels[tabId] {
            return model
        }
        let model = MorphWebPreviewModel()
        codeBrowserModels[tabId] = model
        return model
    }

    func releaseCodeBrowserModel(tabId: String) {
        codeBrowserModels.removeValue(forKey: tabId)
    }

    // MARK: Files

    /// Opens a workspace file by path, at a line when the link names one. A preview replaces the previous preview.
    /// A path that names a folder on this Mac opens in Finder instead of an empty file tab.
    func openCodeInspectorFile(_ request: CodeFileOpenRequest, preview: Bool = false) {
        #if os(macOS)
        if let directoryURL = resolveLocalCodeDirectoryURL(
            source: request.path,
            projectId: request.projectId,
            threadId: request.threadId,
            isLocal: request.isLocal
        ) {
            openLocalFolderInFinder(directoryURL, displayName: request.path)
            return
        }
        #endif
        let name = (request.path as NSString).lastPathComponent
        let localURL = resolveLocalCodeFileURL(
            source: request.path,
            projectId: request.projectId,
            threadId: request.threadId,
            isLocal: request.isLocal
        )
        let ref = CodeInspectorFileRef(
            fileId: "code|\(request.projectId)|\(request.threadId ?? "")|\(request.path)",
            name: name.isEmpty ? request.path : name,
            path: request.path,
            source: request.path,
            localPath: localURL?.path,
            line: request.line,
            projectId: request.projectId,
            threadId: request.threadId,
            isLocal: request.isLocal
        )
        presentCodeInspectorFile(ref, preview: preview)
    }

    /// Opens a file the conversation or the files pane already describes (an artifact, an attachment), in the open
    /// thread's panel.
    func openCodeInspectorFile(_ file: MorphFileItem, load: @escaping (String) async -> Data?) {
        #if os(macOS)
        if let localURL = file.localURL {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: localURL.path, isDirectory: &isDirectory), isDirectory.boolValue {
                openLocalFolderInFinder(localURL, displayName: file.name)
                return
            }
        }
        #endif
        let context = codeInspectorContext
        let isLocal = context.projectId.map { isLocalCodeProject($0) } ?? false
        let ref = CodeInspectorFileRef(
            fileId: file.id,
            name: file.name,
            path: file.path,
            source: file.source,
            mimeType: file.mimeType,
            localPath: file.localURL?.path,
            projectId: context.projectId,
            threadId: context.threadId,
            isLocal: isLocal
        )
        rememberCodeInspectorFileContent(CodeInspectorFileContent(item: file, load: load), for: file.id)
        presentCodeInspectorFile(ref, preview: false)
    }

    #if os(macOS)
    /// Opens a folder on this Mac in Finder, reporting when Finder will not take it.
    private func openLocalFolderInFinder(_ url: URL, displayName: String) {
        if !NSWorkspace.shared.open(url) {
            let name = (displayName as NSString).lastPathComponent
            showError(L("Couldn't open folder: %@", name.isEmpty ? url.lastPathComponent : name))
        }
    }
    #endif

    private func presentCodeInspectorFile(_ ref: CodeInspectorFileRef, preview: Bool) {
        if !isCodeInspectorPresented, codeInspectorWidth < Self.codeFilePanelPreferredWidth {
            codeInspectorWidth = Self.codeFilePanelPreferredWidth
        }
        openCodeInspectorTab(.file(ref, preview: preview))
    }

    private func rememberCodeInspectorFileContent(_ content: CodeInspectorFileContent, for fileId: String) {
        codeInspectorFileContent[fileId] = content
        codeInspectorFileContentOrder.removeAll { $0 == fileId }
        codeInspectorFileContentOrder.append(fileId)
        while codeInspectorFileContentOrder.count > Self.maxCodeInspectorFileContents {
            codeInspectorFileContent.removeValue(forKey: codeInspectorFileContentOrder.removeFirst())
        }
    }

    /// What a file tab shows and how it loads: what was in hand when it opened, or the file again from where it lives.
    func codeInspectorFileContent(for ref: CodeInspectorFileRef) -> CodeInspectorFileContent {
        if let content = codeInspectorFileContent[ref.fileId] {
            return content
        }
        let localURL: URL? = {
            if let localPath = ref.localPath {
                return URL(fileURLWithPath: localPath)
            }
            guard let source = ref.path ?? ref.source else { return nil }
            return resolveLocalCodeDirectoryURL(
                source: source,
                projectId: ref.projectId,
                threadId: ref.threadId,
                isLocal: ref.isLocal
            ) ?? resolveLocalCodeFileURL(
                source: source,
                projectId: ref.projectId,
                threadId: ref.threadId,
                isLocal: ref.isLocal
            )
        }()
        let item = MorphFileItem(
            id: ref.fileId,
            name: ref.name,
            path: ref.path,
            mimeType: ref.mimeType,
            text: nil,
            source: ref.source ?? ref.localPath,
            localURL: localURL
        )
        let state = self
        return CodeInspectorFileContent(item: item) { source in
            if ref.projectId == nil, let localURL {
                return await Task.detached(priority: .userInitiated) {
                    try? Data(contentsOf: localURL)
                }.value
            }
            return await state.loadCodeFileData(source: source, projectId: ref.projectId, threadId: ref.threadId, isLocal: ref.isLocal, preferPreview: false)
        }
    }

    // MARK: Bookkeeping

    /// Keeps the Overview's open side chat in step with the tab showing.
    func noteCodeInspectorTabShown() {
        guard let threadId = selectedCodeThreadId,
              let active = codeInspectorTabs.active, active.kind == .sideChat,
              let sideChatId = active.sideChatId else { return }
        if codeOpenSideChatByParent[threadId] != sideChatId {
            codeOpenSideChatByParent[threadId] = sideChatId
        }
    }
}
