import Foundation
import MorphCore

// MARK: - Side Chat
//
// A side chat asks about a thread while it keeps working, as Codex's side chat and Antigravity's side question do.
// The daemon keeps each one as a hidden child thread that inherits the thread's permission mode, starts from its
// context, and adds nothing to it. Each Side Chat tab of the Mac's right panel shows one of a thread's side chats,
// with its own composer, so several can be open side by side; ⌥⌘S, ⇧⌘L, `/side` (or `/btw`), Ask in Side Chat on
// selected text and the command palette open one.

extension MorphAppState {
    /// The thread's side chats, newest first.
    public func codeSideChats(of parentId: String) -> [CodeThread] {
        codeSideChatsByParent[parentId] ?? []
    }

    /// The side chat the panel last showed for a thread, while it still exists.
    public func openCodeSideChat(for parentId: String) -> CodeThread? {
        guard let id = codeOpenSideChatByParent[parentId] else { return nil }
        return codeSideChats(of: parentId).first { $0.id == id }
    }

    /// Whether a Side Chat tab shows in the panel.
    public var isCodeSideChatShown: Bool {
        isCodeInspectorPresented && codeInspectorTabs.active?.kind == .sideChat
    }

    /// Re-syncs the parent thread box's `hasOverviewContent` scalar after a side chat's draft/messages/run changes.
    func syncCodeOverviewContentForSideChat(threadId: String) {
        guard let parentId = codeThreadsById[threadId]?.parentThreadId,
              let parentBox = codeThreadBoxes[parentId] else { return }
        let next = computeHasCodeOverviewContent(for: parentId)
        if parentBox.hasOverviewContent != next {
            parentBox.hasOverviewContent = next
        }
    }

    /// Whether a parent thread currently has any items to show in the Overview panel.
    public func hasCodeOverviewContent(for parentId: String) -> Bool {
        codeThreadBox(for: parentId).hasOverviewContent
    }

    /// How the Overview card is currently displayed for the active Morph Code thread.
    public var codeOverviewCardPresentation: CodeOverviewCardPresentation {
        guard appMode == .code, codeDestination == .threads,
              let parent = selectedCodeThread, !parent.isSideChat else {
            return .hidden
        }
        return CodeOverviewCardPolicy.presentation(
            hasActiveThread: true,
            hasOverviewContent: hasCodeOverviewContent(for: parent.id),
            isInspectorPresented: isCodeInspectorPresented,
            canvasWidth: Double(codeOverviewCanvasWidth),
            isHiddenForThread: codeOverviewHiddenThreadIds.contains(parent.id),
            isExplicitlyShown: isCodeOverviewExplicitlyShown
        )
    }

    /// Whether the Overview card is on screen.
    public var isCodeOverviewShown: Bool {
        codeOverviewCardPresentation.isVisible
    }

    /// Whether pressing `Esc` should dismiss the floating Overview overlay without affecting the running turn.
    public var canDismissCodeOverviewOverlay: Bool {
        codeOverviewCardPresentation == .floatingOverlay
    }

    /// Whether a side chat still has its first name, which its first request replaces: nothing was asked in it yet.
    static func isUnaskedSideChat(_ thread: CodeThread) -> Bool {
        CodeOverviewSupport.isUnaskedSideChat(thread)
    }

    /// The parent thread's side chats projected for the Overview card (excluding untouched empty slots).
    public func codeOverviewSideChatItems(of parentId: String) -> [CodeOverviewSideChatItem] {
        let sides = codeSideChats(of: parentId)
        guard !sides.isEmpty else { return [] }
        var runningIds = Set<String>()
        var messagesBySide: [String: [CodeMessage]] = [:]
        messagesBySide.reserveCapacity(sides.count)
        var drafts: [String: String] = [:]
        for side in sides {
            let sideBox = codeThreadBox(for: side.id)
            _ = sideBox.messagesRevision
            if sideBox.hasLiveRun {
                runningIds.insert(side.id)
            }
            messagesBySide[side.id] = unobservedCodeMessages(for: side.id)
            let key = CodeComposerDraftKey.thread(side.id)
            if let text = codeDraftsByKey[key]?.text, !text.isEmpty {
                drafts[side.id] = text
            }
        }
        return CodeOverviewSupport.sideChatItems(
            from: sides,
            openSideChatId: isCodeSideChatShown ? codeOpenSideChatByParent[parentId] : nil,
            runningThreadIds: runningIds,
            messagesByThread: messagesBySide,
            draftTextByThread: drafts
        )
    }

    /// ⌥⌘O: toggles the Overview panel in Morph Code.
    public func toggleCodeOverview() {
        let parent = selectedCodeThread.flatMap { $0.isSideChat ? nil : $0 }
        let hasContent = parent.map { hasCodeOverviewContent(for: $0.id) } ?? false
        let isHidden = parent.map { codeOverviewHiddenThreadIds.contains($0.id) } ?? false
        let result = CodeOverviewCardPolicy.toggle(
            isInCodeThreads: appMode == .code && codeDestination == .threads,
            hasActiveThread: parent != nil,
            hasOverviewContent: hasContent,
            isInspectorPresented: isCodeInspectorPresented,
            canvasWidth: Double(codeOverviewCanvasWidth),
            isHiddenForThread: isHidden,
            isExplicitlyShown: isCodeOverviewExplicitlyShown
        )
        if result.switchToCodeThreads {
            appMode = .code
            codeDestination = .threads
        }
        guard let parent else {
            showInfo(L("Open a thread to view its overview and side chats."))
            return
        }
        if result.isHiddenForThread {
            codeOverviewHiddenThreadIds.insert(parent.id)
        } else {
            codeOverviewHiddenThreadIds.remove(parent.id)
        }
        isCodeOverviewExplicitlyShown = result.explicitlyShown
    }

    /// Shows the Overview panel for the active Morph Code thread.
    public func showCodeOverview() {
        appMode = .code
        codeDestination = .threads
        guard let parent = selectedCodeThread, !parent.isSideChat else {
            showInfo(L("Open a thread to view its overview and side chats."))
            return
        }
        let inlineAvailable = CodeOverviewCardPolicy.hasInlineRoom(
            canvasWidth: Double(codeOverviewCanvasWidth),
            isInspectorPresented: isCodeInspectorPresented
        ) && hasCodeOverviewContent(for: parent.id)
        if inlineAvailable {
            codeOverviewHiddenThreadIds.remove(parent.id)
            isCodeOverviewExplicitlyShown = false
        } else {
            isCodeOverviewExplicitlyShown = true
        }
    }

    /// Hides the Overview panel (either dismissing the floating overlay or folding the inline panel for this thread).
    public func dismissCodeOverview() {
        switch codeOverviewCardPresentation {
        case .inlineSide:
            if let parent = selectedCodeThread, !parent.isSideChat {
                codeOverviewHiddenThreadIds.insert(parent.id)
            }
            isCodeOverviewExplicitlyShown = false
        case .floatingOverlay, .hidden:
            isCodeOverviewExplicitlyShown = false
        }
    }

    /// Selects a side chat from the floating Overview card and opens it in its tab of the right panel.
    public func openCodeSideChatFromOverview(_ side: CodeThread) {
        guard let parentId = side.parentThreadId else { return }
        isCodeOverviewExplicitlyShown = false
        codeOpenSideChatByParent[parentId] = side.id
        openCodeInspectorTab(.sideChat(side.id))
        // Defer focus one MainActor hop so the tab's pane comes onscreen first.
        let sideId = side.id
        Task { @MainActor [weak self] in
            guard let self, self.isCodeSideChatShown, self.codeInspectorTabs.active?.sideChatId == sideId else { return }
            self.codeSideChatFocusRequest = sideId
        }
    }

    /// ⌥⌘S: shows the selected thread's side chat, or hides the panel while one shows. Text selected in an answer
    /// goes into the side chat's composer as a quote instead.
    public func toggleCodeSideChat(quote: String? = nil) {
        let quote = quote.map(CodeQuote.normalized) ?? ""
        if isCodeSideChatShown, quote.isEmpty {
            isCodeInspectorPresented = false
            return
        }
        Task { await showCodeSideChat(quote: quote.isEmpty ? nil : CodeQuote(text: quote)) }
    }

    /// Quotes selected text into Side Chat (from the floating selection bar, context menu, or ⇧⌘L).
    ///
    /// When the right panel is open and actively showing a Side Chat tab, appends the quote to that open Side Chat.
    /// Otherwise (panel hidden, launcher, or showing another tab such as Changes, Files, Terminal, Browser, or File),
    /// opens the right panel on a fresh Side Chat and adds the quote there.
    public func quoteSelectionInSideChat(for thread: CodeThread? = nil, quote: CodeQuote) async {
        let text = CodeQuote.normalized(quote.text)
        guard !text.isEmpty else { return }
        var normalizedQuote = quote
        normalizedQuote.text = text

        guard let parent = thread ?? selectedCodeThread, !parent.isSideChat else {
            showInfo(L("Open a thread to start a side chat."))
            return
        }
        if selectedCodeThread?.id != parent.id {
            await selectCodeThread(parent)
        }
        isCodeOverviewExplicitlyShown = false

        switch CodeSideChatQuotePolicy.resolveTarget(
            isInspectorPresented: isCodeInspectorPresented,
            activeTab: codeInspectorTabs.active
        ) {
        case .activeSideChatTab(let tabId):
            appMode = .code
            let existingSide: CodeThread? = codeInspectorTabs.tab(tabId)?.sideChatId.flatMap { id in
                codeSideChats(of: parent.id).first { $0.id == id }
            }
            let side: CodeThread?
            if let existingSide {
                codeOpenSideChatByParent[parent.id] = existingSide.id
                side = existingSide
            } else {
                side = await bindCodeSideChatTab(tabId, parent: parent, fresh: false)
            }
            guard let side else { return }
            addSideChatQuote(normalizedQuote, to: side.id)
            codeSideChatFocusRequest = side.id

        case .newSideChat:
            await showCodeSideChat(for: parent, quote: normalizedQuote, newChat: true)
        }
    }

    /// Shows a Side Chat tab for a thread, the selected one by default, with a side chat in it, and puts the focus in
    /// its composer. The panel is the main window's, so another thread is selected there first.
    /// - Parameters:
    ///   - quote: Goes into the side chat's composer as a quoted passage.
    ///   - question: Goes out at once, in a new side chat.
    ///   - newChat: Starts over in a new side chat, in a new tab, rather than the one shown last.
    public func showCodeSideChat(
        for thread: CodeThread? = nil,
        quote: CodeQuote? = nil,
        question: String? = nil,
        newChat: Bool = false
    ) async {
        guard let parent = thread ?? selectedCodeThread, !parent.isSideChat else {
            showInfo(L("Open a thread to start a side chat."))
            return
        }
        if selectedCodeThread?.id != parent.id {
            await selectCodeThread(parent)
        }
        isCodeOverviewExplicitlyShown = false
        let fresh = newChat || question != nil
        // The tab shows at once; its side chat fills in when the daemon answers.
        let tabId: String
        let isNewTab: Bool
        if !fresh, let existing = codeInspectorTabs.mostRecent(.sideChat) {
            tabId = existing.id
            isNewTab = false
            if let sideChatId = existing.sideChatId {
                codeOpenSideChatByParent[parent.id] = sideChatId
            }
            appMode = .code
            activateCodeInspectorTab(existing.id)
            presentCodeInspector()
        } else {
            tabId = openCodeInspectorTab(.sideChat(nil))
            isNewTab = true
        }
        guard let side = await bindCodeSideChatTab(tabId, parent: parent, fresh: fresh) else {
            if isNewTab {
                mutateCodeInspectorTabs(forThreadId: parent.id) { $0.close(tabId) }
                if codeInspectorTabs.isEmpty { isCodeInspectorPresented = false }
            }
            return
        }
        if let quote {
            addSideChatQuote(quote, to: side.id)
        }
        codeSideChatFocusRequest = side.id
        if let question = question?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty,
           let submission = beginCodePromptForThread(
               threadId: side.id,
               rawPrompt: question,
               model: side.model,
               effort: side.reasoningEffort,
               accessMode: side.accessMode ?? parent.accessMode
           ) {
            _ = await finishCodePromptForThread(submission)
        }
    }

    /// Puts a side chat in a Side Chat tab: the one it showed, else one no other tab shows, else a new one. When
    /// another tab of the thread already shows the side chat it lands on, that tab comes forward and this one closes.
    /// Coalesces concurrent bind calls for the same tab so a freshly opened pane's `.task` never races with
    /// `showCodeSideChat(newChat: true)`.
    @discardableResult
    func bindCodeSideChatTab(_ tabId: String, parent: CodeThread, fresh: Bool = false) async -> CodeThread? {
        if let inFlight = codeBindingSideChatTasks[tabId] {
            return await inFlight.value
        }
        let task = Task<CodeThread?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            let tabs = self.codeInspectorStore.state(forThreadId: parent.id).tabs
            let current = parent.id == self.selectedCodeThreadId ? self.codeInspectorTabs : tabs
            let shownElsewhere = Set(current.tabs(of: .sideChat).filter { $0.id != tabId }.compactMap(\.sideChatId))
            if !fresh, let id = current.tab(tabId)?.sideChatId, !shownElsewhere.contains(id) {
                self.codeOpenSideChatByParent[parent.id] = id
            }
            guard let side = await self.ensureCodeSideChat(parent: parent, fresh: fresh, excluding: shownElsewhere) else {
                return nil
            }
            self.mutateCodeInspectorTabs(forThreadId: parent.id) { list in
                if let other = list.tab(showingSideChat: side.id), other.id != tabId {
                    list.close(tabId)
                    list.activate(other.id)
                } else {
                    list.update(tabId) { $0.sideChatId = side.id }
                }
            }
            self.noteCodeInspectorTabShown()
            return side
        }
        codeBindingSideChatTasks[tabId] = task
        let result = await task.value
        codeBindingSideChatTasks.removeValue(forKey: tabId)
        return result
    }

    /// Puts a passage among a side chat's composer quotes, where the panel's composer picks it up.
    private func addSideChatQuote(_ quote: CodeQuote, to sideId: String) {
        let text = CodeQuote.normalized(quote.text)
        guard !text.isEmpty else { return }
        let key = CodeComposerDraftKey.thread(sideId)
        var draft = codeDraftsByKey[key] ?? CodeComposerDraft()
        guard !draft.quotes.contains(where: { $0.text == text }) else { return }
        guard draft.quotes.count < CodeQuote.maxCount else {
            showInfo(L("A request quotes up to %@ passages.", CodeQuote.maxCount))
            return
        }
        var kept = quote
        kept.text = text
        draft.quotes.append(kept)
        storeCodeDraft(draft, forKey: key)
        codeDraftRevisionByThread[sideId, default: 0] += 1
    }

    /// The side chat a tab shows for a thread: the one the panel showed, else the newest, else a new one, leaving out
    /// those other tabs show. A fresh one is a side chat nothing was asked in yet (with no unsent draft or quotes),
    /// on the thread's current model, made when there is none.
    @discardableResult
    func ensureCodeSideChat(parent: CodeThread, fresh: Bool, excluding shownElsewhere: Set<String> = []) async -> CodeThread? {
        let existing = codeSideChats(of: parent.id)
        let available = existing.filter { !shownElsewhere.contains($0.id) }
        if !fresh, let open = openCodeSideChat(for: parent.id).flatMap({ shownElsewhere.contains($0.id) ? nil : $0 }) ?? available.first {
            codeOpenSideChatByParent[parent.id] = open.id
            return open
        }
        let unaskedEmpty = available.filter { side in
            let key = CodeComposerDraftKey.thread(side.id)
            let hasDraft = !(codeDraftsByKey[key]?.isEmpty ?? true)
            let hasMessages = hasUnobservedCodeMessages(for: side.id)
            return CodeSideChatQuotePolicy.canReuseEmptyUnaskedSideChat(
                isUnasked: Self.isUnaskedSideChat(side),
                isRunning: codeLiveRuns[side.id] != nil,
                hasMessages: hasMessages,
                hasDraft: hasDraft,
                matchesParentConfig: true
            )
        }
        if let reusable = unaskedEmpty.first(where: {
            $0.model == parent.model
                && $0.reasoningEffort == parent.reasoningEffort
                && $0.accessMode == parent.accessMode
        }) {
            codeOpenSideChatByParent[parent.id] = reusable.id
            return reusable
        }
        // One made on a model the thread no longer runs would not continue its session; nothing in it is lost.
        for stale in unaskedEmpty {
            Task { await deleteCodeThread(id: stale.id, quiet: true) }
        }
        let isLocal = isLocalCodeThread(parent.id)
        do {
            let created = try await codeTransport(local: isLocal)
                .createCodeSideChat(threadId: parent.id, model: nil, effort: nil)
            applyThreadUpdateInMemory(created, isLocal: isLocal)
            codeOpenSideChatByParent[parent.id] = created.id
            return created
        } catch {
            showError(L("Couldn't start a side chat. %@", error.localizedDescription))
            return nil
        }
    }

    /// Shows another of the thread's side chats in a Side Chat tab, or brings forward the tab already showing it.
    public func selectCodeSideChat(_ side: CodeThread, inTab tabId: String) {
        guard let parentId = side.parentThreadId else { return }
        mutateCodeInspectorTabs(forThreadId: parentId) { list in
            if let other = list.tab(showingSideChat: side.id) {
                list.activate(other.id)
            } else {
                list.update(tabId) { $0.sideChatId = side.id }
                list.activate(tabId)
            }
        }
        codeOpenSideChatByParent[parentId] = side.id
        codeSideChatFocusRequest = side.id
    }

    /// Opens a side chat where it lives, beside its thread, as a notification about it does.
    public func revealCodeSideChat(_ side: CodeThread) async {
        guard let parentId = side.parentThreadId,
              let parent = codeThread(id: parentId) else { return }
        if selectedCodeThread?.id != parentId {
            await selectCodeThread(parent)
        }
        codeOpenSideChatByParent[parentId] = side.id
        isCodeOverviewExplicitlyShown = false
        openCodeInspectorTab(.sideChat(side.id))
    }

    /// Continues a side chat as a thread of its own: a child of its thread in the sidebar, with the thread's
    /// conversation it knew in front of its own, running with the thread's permission mode.
    public func continueCodeSideChatAsThread(_ side: CodeThread) async {
        let isLocal = isLocalCodeThread(side.id)
        do {
            let res = try await codeTransport(local: isLocal).promoteCodeSideChat(threadId: side.id)
            setCodeMessages(res.messages, for: res.thread.id)
            applyThreadUpdateInMemory(res.thread, isLocal: isLocal)
            if let parentId = side.parentThreadId {
                if codeOpenSideChatByParent[parentId] == side.id {
                    codeOpenSideChatByParent.removeValue(forKey: parentId)
                }
                closeCodeSideChatTabs(showing: side.id, parentId: parentId)
            }
            await selectCodeThread(res.thread)
            showInfo(L("Continued the side chat as a thread."))
        } catch {
            showError(L("Couldn't continue the side chat as a thread. %@", error.localizedDescription))
        }
    }

    /// Deletes a side chat, stopping it if it is answering, and closes its tab.
    public func deleteCodeSideChat(_ side: CodeThread) async {
        if let parentId = side.parentThreadId {
            if codeOpenSideChatByParent[parentId] == side.id {
                codeOpenSideChatByParent.removeValue(forKey: parentId)
            }
            closeCodeSideChatTabs(showing: side.id, parentId: parentId)
        }
        await deleteCodeThread(id: side.id)
    }

    /// Closes the tabs of a thread's panel that show a side chat that is gone; the panel hides with its last tab.
    private func closeCodeSideChatTabs(showing sideId: String, parentId: String) {
        mutateCodeInspectorTabs(forThreadId: parentId) { list in
            list.closeAll { $0.kind == .sideChat && $0.sideChatId == sideId }
        }
        if parentId == selectedCodeThreadId, codeInspectorTabs.isEmpty {
            isCodeInspectorPresented = false
        } else if parentId != selectedCodeThreadId, codeInspectorStore.state(forThreadId: parentId).tabs.isEmpty {
            codeInspectorStore.setPresented(false, forThreadId: parentId)
        }
    }
}
