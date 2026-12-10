import Foundation
import MorphCore

// MARK: - Side Chat
//
// A side chat asks about a thread while it keeps working, as Codex's side chat and Antigravity's side question do.
// The daemon keeps each one as a hidden, read-only child thread that starts from the thread's context and adds
// nothing to it. The Side Chat tab of the inspector shows one of a thread's side chats at a time, with its own
// composer; ⌘⌥S, `/side` (or `/btw`), Ask in Side Chat on selected text and the command palette open it.

extension MorphAppState {
    /// The thread's side chats, newest first.
    public func codeSideChats(of parentId: String) -> [CodeThread] {
        codeSideChatsByParent[parentId] ?? []
    }

    /// The side chat the panel shows for a thread, while it still exists.
    public func openCodeSideChat(for parentId: String) -> CodeThread? {
        guard let id = codeOpenSideChatByParent[parentId] else { return nil }
        return codeSideChats(of: parentId).first { $0.id == id }
    }

    /// Whether the Side Chat panel is on screen.
    public var isCodeSideChatShown: Bool {
        isCodeInspectorPresented && codeInspectorSection == .sideChat
    }

    /// Whether a side chat still has its first name, which its first request replaces: nothing was asked in it yet.
    static func isUnaskedSideChat(_ thread: CodeThread) -> Bool {
        thread.title == "Side Chat" || thread.title == "사이드 챗"
    }

    /// ⌘⌥S: shows the selected thread's side chat, or hides the panel while it shows. Text selected in an answer
    /// goes into the side chat's composer as a quote instead.
    public func toggleCodeSideChat(quote: String? = nil) {
        let quote = quote?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if isCodeSideChatShown, quote.isEmpty {
            isCodeInspectorPresented = false
            return
        }
        Task { await showCodeSideChat(quote: quote.isEmpty ? nil : quote) }
    }

    /// Shows the Side Chat panel for a thread, the selected one by default, with a side chat in it, and puts the focus
    /// in its composer. The panel is the main window's, so another thread is selected there first.
    /// - Parameters:
    ///   - quote: Goes into the side chat's composer as a Markdown quote.
    ///   - question: Goes out at once, in a new side chat.
    ///   - newChat: Starts over in a new side chat rather than the one the panel shows.
    public func showCodeSideChat(
        for thread: CodeThread? = nil,
        quote: String? = nil,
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
        codeInspectorSection = .sideChat
        isCodeInspectorPresented = true
        guard let side = await ensureCodeSideChat(parent: parent, fresh: newChat || question != nil) else { return }
        if let quote, !quote.isEmpty {
            let key = CodeComposerDraftKey.thread(side.id)
            var draft = codeDraftsByKey[key] ?? CodeComposerDraft()
            draft.text = Self.sideChatQuote(quote) + draft.text
            codeDraftsByKey[key] = draft
            codeDraftRevisionByThread[side.id, default: 0] += 1
        }
        codeSideChatFocusRequest = side.id
        if let question = question?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty,
           let submission = beginCodePromptForThread(
               threadId: side.id,
               rawPrompt: question,
               model: side.model,
               effort: side.reasoningEffort,
               accessMode: .plan
           ) {
            _ = await finishCodePromptForThread(submission)
        }
    }

    /// The side chat the panel shows for a thread: the one it showed, else the newest, else a new one. A fresh one
    /// is a side chat nothing was asked in yet, on the thread's current model, made when there is none.
    @discardableResult
    func ensureCodeSideChat(parent: CodeThread, fresh: Bool) async -> CodeThread? {
        let existing = codeSideChats(of: parent.id)
        if !fresh, let open = openCodeSideChat(for: parent.id) ?? existing.first {
            codeOpenSideChatByParent[parent.id] = open.id
            return open
        }
        let unasked = existing.filter { Self.isUnaskedSideChat($0) && codeLiveRuns[$0.id] == nil }
        if let reusable = unasked.first(where: { $0.model == parent.model && $0.reasoningEffort == parent.reasoningEffort }) {
            codeOpenSideChatByParent[parent.id] = reusable.id
            return reusable
        }
        // One made on a model the thread no longer runs would not continue its session; nothing in it is lost.
        for stale in unasked {
            Task { await removeCodeSideChat(stale, quietly: true) }
        }
        do {
            let created = try await codeTransport(local: isLocalCodeThread(parent.id))
                .createCodeSideChat(threadId: parent.id, model: nil, effort: nil)
            applyThreadUpdateInMemory(created)
            codeOpenSideChatByParent[parent.id] = created.id
            return created
        } catch {
            showError(L("Couldn't start a side chat. %@", error.localizedDescription))
            return nil
        }
    }

    /// Shows another of the thread's side chats in the panel.
    public func selectCodeSideChat(_ side: CodeThread) {
        guard let parentId = side.parentThreadId else { return }
        codeOpenSideChatByParent[parentId] = side.id
        codeSideChatFocusRequest = side.id
    }

    /// Opens a side chat where it lives, beside its thread, as a notification about it does.
    public func revealCodeSideChat(_ side: CodeThread) async {
        guard let parentId = side.parentThreadId,
              let parent = codeThreads.first(where: { $0.id == parentId }) else { return }
        if selectedCodeThread?.id != parentId {
            await selectCodeThread(parent)
        }
        codeOpenSideChatByParent[parentId] = side.id
        codeInspectorSection = .sideChat
        isCodeInspectorPresented = true
    }

    /// Continues a side chat as a thread of its own: a child of its thread in the sidebar, with the thread's
    /// conversation it knew in front of its own, running with the thread's permission mode.
    public func continueCodeSideChatAsThread(_ side: CodeThread) async {
        do {
            let res = try await codeTransport(local: isLocalCodeThread(side.id)).promoteCodeSideChat(threadId: side.id)
            codeMessagesByThread[res.thread.id] = res.messages
            store.cacheCodeMessagesAsync(res.messages, threadId: res.thread.id)
            applyThreadUpdateInMemory(res.thread)
            if let parentId = side.parentThreadId, codeOpenSideChatByParent[parentId] == side.id {
                codeOpenSideChatByParent.removeValue(forKey: parentId)
            }
            isCodeInspectorPresented = false
            await selectCodeThread(res.thread)
            showInfo(L("Continued the side chat as a thread."))
        } catch {
            showError(L("Couldn't continue the side chat as a thread. %@", error.localizedDescription))
        }
    }

    /// Deletes a side chat, stopping it if it is answering.
    public func deleteCodeSideChat(_ side: CodeThread) async {
        await removeCodeSideChat(side, quietly: false)
    }

    private func removeCodeSideChat(_ side: CodeThread, quietly: Bool) async {
        do {
            try await codeTransport(local: isLocalCodeThread(side.id)).deleteCodeThread(id: side.id)
        } catch SyncError.httpStatus(404, _) {
        } catch {
            if !quietly {
                showError(L("Couldn't delete the side chat. %@", error.localizedDescription))
            }
            return
        }
        removeDeletedCodeThread(side.id)
        if let parentId = side.parentThreadId, codeOpenSideChatByParent[parentId] == side.id {
            codeOpenSideChatByParent.removeValue(forKey: parentId)
        }
    }

    /// Selected text as a Markdown quote with a blank line after it, ready for a question.
    static func sideChatQuote(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.map { $0.isEmpty ? ">" : "> \($0)" }.joined(separator: "\n") + "\n\n"
    }
}
