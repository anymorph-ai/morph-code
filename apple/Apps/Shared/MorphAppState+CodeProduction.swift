import Foundation
import UniformTypeIdentifiers
import MorphCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Production Coding Agent Extensions for MorphAppState

extension MorphAppState {
    // MARK: - Per-Thread Composer Drafts

    var currentCodeDraftKey: String {
        CodeComposerDraftKey.key(forSelectedThreadId: selectedCodeThreadId)
    }

    func appendCodeAttachment(_ attachment: CodeImageAttachment, toDraftKey targetKey: String) {
        if currentCodeDraftKey == targetKey {
            codeComposerAttachments.append(attachment)
            saveCurrentCodeDraft()
        } else {
            var draft = codeDraftsByKey[targetKey] ?? CodeComposerDraft()
            draft.attachments.append(attachment)
            codeDraftsByKey[targetKey] = draft
        }
    }

    func saveCurrentCodeDraft() {
        let key = currentCodeDraftKey
        let draft = CodeComposerDraft(text: codeComposerText, attachments: codeComposerAttachments)
        if draft.isEmpty {
            codeDraftsByKey.removeValue(forKey: key)
        } else {
            codeDraftsByKey[key] = draft
        }
        store.saveCodeDraftAsync(key: key, text: codeComposerText)
    }

    func restoreCurrentCodeDraft() {
        let key = currentCodeDraftKey
        let draft = codeDraftsByKey[key] ?? CodeComposerDraft()
        codeComposerText = draft.text
        codeComposerAttachments = draft.attachments
    }

    public func clearCurrentCodeDraft() {
        let key = currentCodeDraftKey
        codeDraftsByKey.removeValue(forKey: key)
        store.saveCodeDraftAsync(key: key, text: "")
    }

    /// Empties the composer for a request that is on its way, along with the draft kept for this screen. Sending
    /// from the new-thread screen moves to the new thread without saving the draft again, so a kept draft would
    /// come back the next time the member opens a new thread.
    func clearSentCodeComposer() {
        codeComposerText = ""
        codeComposerAttachments = []
        clearCurrentCodeDraft()
    }

    // MARK: - General Non-Image File Attachments

    /// Attaches both images (normalized via `attachCodeImages`) and general workspace/document files
    /// (PDF, CSV, JSON, Markdown, code, text, ZIP up to 15 MB) to the composer.
    public func attachCodeFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        var imagePicks: [MorphPickedImage] = []
        var generalURLs: [URL] = []

        for url in urls {
            let ext = url.pathExtension.lowercased()
            let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "tif", "bmp"]
            if imageExts.contains(ext) {
                imagePicks.append(.file(url))
            } else {
                generalURLs.append(url)
            }
        }

        if !imagePicks.isEmpty {
            attachCodeImages(imagePicks)
        }

        guard !generalURLs.isEmpty else { return }
        let targetDraftKey = currentCodeDraftKey
        let maxBytes = 15 * 1024 * 1024
        Task {
            var failed: [String] = []
            for url in generalURLs {
                let attachment: CodeImageAttachment? = await Task.detached(priority: .userInitiated) { () -> CodeImageAttachment? in
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    do {
                        let data = try Data(contentsOf: url)
                        guard !data.isEmpty, data.count <= maxBytes else {
                            return nil
                        }
                        let mime = Self.mimeTypeForFileURL(url)
                        return CodeImageAttachment(
                            id: UUID().uuidString,
                            path: url.path,
                            name: url.lastPathComponent,
                            mimeType: mime,
                            sizeBytes: Int64(data.count),
                            dataBase64: data.base64EncodedString()
                        )
                    } catch {
                        return nil
                    }
                }.value
                if let att = attachment {
                    appendCodeAttachment(att, toDraftKey: targetDraftKey)
                } else {
                    failed.append(url.lastPathComponent)
                }
            }
            if !failed.isEmpty {
                let joined = failed.map { "‘\($0)’" }.joined(separator: ", ")
                showError(L("Couldn't attach files: %@ (maximum size is 15 MB).", joined))
            }
        }
    }

    private nonisolated static func mimeTypeForFileURL(_ url: URL) -> String {
        if let utType = UTType(filenameExtension: url.pathExtension), let preferred = utType.preferredMIMEType {
            return preferred
        }
        switch url.pathExtension.lowercased() {
        case "md", "markdown": return "text/markdown"
        case "json": return "application/json"
        case "csv": return "text/csv"
        case "pdf": return "application/pdf"
        case "yaml", "yml": return "text/yaml"
        case "zip": return "application/zip"
        case "swift", "go", "ts", "tsx", "js", "jsx", "py", "rs", "sh", "sql", "txt", "log":
            return "text/plain"
        default:
            return "application/octet-stream"
        }
    }

    // MARK: - Pagination, Pinning, Compaction, Fork, Export

    public func loadOlderCodeMessages(threadId: String) async {
        guard !isLoadingOlderCodeMessages else { return }
        guard codeThreadHasMoreByThread[threadId] == true else { return }
        guard let oldestId = codeMessagesByThread[threadId]?.first?.id else { return }
        isLoadingOlderCodeMessages = true
        defer { isLoadingOlderCodeMessages = false }
        do {
            let res = try await codeTransport(local: isLocalCodeThread(threadId))
                .fetchCodeMessagesPage(threadId: threadId, before: oldestId, limit: 80)
            var current = codeMessagesByThread[threadId] ?? []
            let existingIds = Set(current.map(\.id))
            let prepended = res.messages.filter { !existingIds.contains($0.id) }
            current.insert(contentsOf: prepended, at: 0)
            codeMessagesByThread[threadId] = current
            codeThreadHasMoreByThread[threadId] = res.hasMore ?? false
            codeThreadTotalCountByThread[threadId] = res.totalCount ?? current.count
            store.cacheCodeMessagesAsync(current, threadId: threadId)
            store.indexCodeMessagesAsync(threadId: threadId, projectId: res.thread.projectId, threadTitle: res.thread.title, messages: current)
        } catch {
            showError(L("Couldn't load earlier messages. %@", error.localizedDescription))
        }
    }

    public func toggleCodeThreadPinned(id: String) async {
        guard var thread = codeThreads.first(where: { $0.id == id }) else { return }
        let isLocal = isLocalCodeThread(id)
        let previous = thread
        let nextPinned = !thread.isPinned
        thread.pinned = nextPinned
        applyThreadUpdateInMemory(thread, isLocal: isLocal)
        do {
            let updated = try await codeTransport(local: isLocal).updateCodeThreadPinned(threadId: id, pinned: nextPinned)
            applyThreadUpdateInMemory(updated, isLocal: isLocal)
        } catch {
            applyThreadUpdateInMemory(previous, isLocal: isLocal)
            showError(L("Couldn't update thread pin. %@", error.localizedDescription))
        }
    }

    public func compactCodeThread(threadId: String) async {
        guard !isCompactingCodeThread else { return }
        isCompactingCodeThread = true
        defer { isCompactingCodeThread = false }
        let isLocal = isLocalCodeThread(threadId)
        do {
            let res = try await codeTransport(local: isLocal).compactCodeThread(threadId: threadId)
            if let thread = res.thread {
                applyThreadUpdateInMemory(thread, isLocal: isLocal)
            } else if let usage = res.usage, var thread = codeThreads.first(where: { $0.id == threadId }) {
                thread.usage = usage
                applyThreadUpdateInMemory(thread, isLocal: isLocal)
            }
            await loadCodeMessages(threadId: threadId)
            showInfo(L("Compacted conversation to free up context."))
        } catch {
            showError(L("Couldn't compact context. %@", error.localizedDescription))
        }
    }

    public func forkCodeThreadWithOptions(
        threadId: String,
        upToMessageId: String? = nil,
        createWorktree: Bool = false,
        branch: String? = nil,
        baseBranch: String? = nil
    ) async {
        do {
            let res = try await codeTransport(local: isLocalCodeThread(threadId)).forkCodeThread(
                threadId: threadId,
                upToMessageId: upToMessageId,
                createWorktree: createWorktree,
                branch: branch,
                baseBranch: baseBranch
            )
            codeMessagesByThread[res.thread.id] = res.messages
            await refreshCodeState()
            await selectCodeThread(res.thread)
            if createWorktree, let br = res.thread.branch {
                showInfo(L("Forked conversation into new worktree (%@).", br))
            } else if res.nativeFork == true {
                showInfo(L("Forked conversation with session context preserved."))
            } else {
                showInfo(L("Forked conversation into a new thread."))
            }
        } catch {
            showError(L("Couldn't fork conversation. %@", error.localizedDescription))
        }
    }

    public func exportCodeThreadMarkdown(threadId: String) async -> CodeThreadExportResponse? {
        do {
            return try await codeTransport(local: isLocalCodeThread(threadId)).exportCodeThread(threadId: threadId)
        } catch {
            showError(L("Couldn't export Markdown. %@", error.localizedDescription))
            return nil
        }
    }

    // MARK: - Enhanced Approvals & Prefix Allowlist Rules

    public func decideCodeApprovalWithFeedback(
        id: String,
        decision: String,
        reason: String? = nil,
        prefix: String? = nil,
        scope: String? = nil,
        threadId: String? = nil
    ) async {
        // Optimistic removal from pending approvals & live run with targeted rollback on failure.
        let removedApproval = localCodeState?.approvals.first(where: { $0.id == id })
        let liveTid = threadId ?? removedApproval?.threadId
        let removedLiveApproval: CodeApproval? = liveTid.flatMap { tid in
            guard codeLiveRuns[tid]?.approval?.id == id else { return nil }
            let existing = codeLiveRuns[tid]?.approval
            codeLiveRuns[tid]?.approval = nil
            return existing
        }
        localCodeState = localCodeState?.removingApproval(id)
        do {
            _ = try await codeTransport(local: true).decideCodeApproval(
                id: id,
                decision: decision,
                reason: reason?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                prefix: prefix?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                scope: scope
            )
            Task { [weak self] in
                await self?.refreshCodeStateQuietly()
                await self?.refreshCodeApprovalRules()
            }
            switch decision {
            case "denied":
                showInfo(reason?.isEmpty == false ? L("Denied with feedback.") : L("Execution denied."))
            case "allow_prefix":
                showInfo(L("Added prefix rule and approved execution."))
            default:
                showInfo(L("Execution approved."))
            }
        } catch {
            if let removedApproval {
                localCodeState = localCodeState?.restoringApproval(removedApproval)
            }
            if let liveTid, let removedLiveApproval, codeLiveRuns[liveTid]?.approval == nil {
                codeLiveRuns[liveTid]?.approval = removedLiveApproval
            }
            showError(L("Could not process approval: %@", error.localizedDescription))
        }
    }

    public func refreshCodeApprovalRules() async {
        if let rules = try? await codeTransport(local: true).fetchCodeApprovalRules() {
            codeApprovalRules = rules
        }
    }

    public func createCodeApprovalRule(projectId: String?, actionKind: String?, prefix: String, local: Bool = true) async -> Bool {
        let clean = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        do {
            let rule = try await codeTransport(local: local).createCodeApprovalRule(
                projectId: projectId,
                actionKind: actionKind,
                prefix: clean
            )
            codeApprovalRules.insert(rule, at: 0)
            showInfo(L("Added allow rule “%@”.", rule.prefix))
            return true
        } catch {
            showError(L("Couldn't add allow rule. %@", error.localizedDescription))
            return false
        }
    }

    public func deleteCodeApprovalRule(id: String) async {
        for isLocal in [true, false] {
            _ = try? await codeTransport(local: isLocal).deleteCodeApprovalRule(id: id)
        }
        codeApprovalRules.removeAll { $0.id == id }
        showInfo(L("Deleted allow rule."))
    }

    // MARK: - Git Remote, Branch Diff, PR/CI & Worktree Lifecycle

    public func gitPushCode(projectId: String, threadId: String?, setUpstream: Bool = true, forceWithLease: Bool = false) async {
        isBusyCodeGitOp = true
        defer { isBusyCodeGitOp = false }
        do {
            let res = try await codeTransport(local: isLocalCodeProject(projectId)).gitPush(
                projectId: projectId,
                threadId: threadId,
                remote: nil,
                branch: nil,
                setUpstream: setUpstream,
                forceWithLease: forceWithLease
            )
            if let git = res.git { storeCodeGitStatus(git, projectId: projectId, threadId: threadId) }
            await refreshCodeGitPR(projectId: projectId, threadId: threadId)
            showInfo(L("Pushed to remote."))
        } catch {
            showError(L("Couldn't push. %@", error.localizedDescription))
        }
    }

    public func gitPullCode(projectId: String, threadId: String?, rebase: Bool = false) async {
        isBusyCodeGitOp = true
        defer { isBusyCodeGitOp = false }
        do {
            let res = try await codeTransport(local: isLocalCodeProject(projectId)).gitPull(
                projectId: projectId,
                threadId: threadId,
                rebase: rebase
            )
            if let git = res.git { storeCodeGitStatus(git, projectId: projectId, threadId: threadId) }
            showInfo(rebase ? L("Rebased onto remote changes.") : L("Pulled remote changes."))
        } catch {
            showError(L("Couldn't pull. %@", error.localizedDescription))
        }
    }

    public func gitFetchCode(projectId: String, threadId: String?) async {
        isBusyCodeGitOp = true
        defer { isBusyCodeGitOp = false }
        do {
            let res = try await codeTransport(local: isLocalCodeProject(projectId)).gitFetch(projectId: projectId, threadId: threadId)
            if let git = res.git { storeCodeGitStatus(git, projectId: projectId, threadId: threadId) }
            showInfo(L("Fetched remote branches."))
        } catch {
            showError(L("Couldn't fetch. %@", error.localizedDescription))
        }
    }

    public func gitStashCode(projectId: String, threadId: String?, action: String, message: String? = nil, includeUntracked: Bool = true) async {
        isBusyCodeGitOp = true
        defer { isBusyCodeGitOp = false }
        do {
            let res = try await codeTransport(local: isLocalCodeProject(projectId)).gitStash(
                projectId: projectId,
                threadId: threadId,
                action: action,
                message: message,
                includeUntracked: includeUntracked
            )
            if let git = res.git { storeCodeGitStatus(git, projectId: projectId, threadId: threadId) }
            if let stashes = res.stashes { codeGitStashesByProject[projectId] = stashes }
            if action == "push" {
                showInfo(L("Stashed changes."))
            } else if action == "pop" {
                showInfo(L("Popped latest stash."))
            }
        } catch {
            showError(L("Stash failed. %@", error.localizedDescription))
        }
    }

    public func refreshCodeGitBranchDiff(projectId: String, threadId: String?, base: String? = nil) async {
        do {
            let diff = try await codeTransport(local: isLocalCodeProject(projectId))
                .fetchCodeGitBranchDiff(projectId: projectId, threadId: threadId, base: base)
            codeGitBranchDiffByProject[projectId] = diff
        } catch {
            // Non-git or single-commit repo
        }
    }

    public func generateCodeCommitMessage(projectId: String, threadId: String?, stagedOnly: Bool = false) async -> String? {
        do {
            return try await codeTransport(local: isLocalCodeProject(projectId))
                .generateCodeCommitMessage(projectId: projectId, threadId: threadId, stagedOnly: stagedOnly)
        } catch {
            showError(L("Couldn't generate commit message. %@", error.localizedDescription))
            return nil
        }
    }

    public func commitCodeGitWithOptions(projectId: String, threadId: String?, message: String, amend: Bool) async -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        do {
            let res = try await codeTransport(local: isLocalCodeProject(projectId))
                .commitCodeGit(projectId: projectId, threadId: threadId, message: trimmed, amend: amend)
            storeCodeGitStatus(res.git, projectId: projectId, threadId: threadId)
            codeGitFileDiffs = codeGitFileDiffs.filter { !$0.key.hasPrefix("\(projectId)|") }
            let shortSHA = res.commit.map { " (\($0))" } ?? ""
            showInfo(amend ? L("Amended last commit%@.", shortSHA) : L("Committed%@.", shortSHA))
            return true
        } catch {
            showError(L("Couldn't commit. %@", error.localizedDescription))
            return false
        }
    }

    public func refreshCodeGitPR(projectId: String, threadId: String?) async {
        do {
            let status = try await codeTransport(local: isLocalCodeProject(projectId))
                .fetchCodeGitPR(projectId: projectId, threadId: threadId)
            storeCodeGitPR(status, projectId: projectId, threadId: threadId)
        } catch {
            // gh unavailable or offline
        }
    }

    public func createCodeGitPR(projectId: String, threadId: String?, title: String, body: String, base: String? = nil, draft: Bool = false) async -> Bool {
        isBusyCodeGitOp = true
        defer { isBusyCodeGitOp = false }
        do {
            let res = try await codeTransport(local: isLocalCodeProject(projectId))
                .createCodeGitPR(projectId: projectId, threadId: threadId, title: title, body: body, base: base, draft: draft)
            if let pr = res.pr {
                storeCodeGitPR(CodeGitPRStatusResponse(available: true, pr: pr, error: nil), projectId: projectId, threadId: threadId)
                showInfo(L("Created PR #%@.", pr.number))
            } else {
                await refreshCodeGitPR(projectId: projectId, threadId: threadId)
                showInfo(L("Created Pull Request."))
            }
            return true
        } catch {
            showError(L("Couldn't create PR. %@", error.localizedDescription))
            return false
        }
    }

    public func mergeCodeGitPR(projectId: String, threadId: String?, number: Int? = nil, method: String = "squash", deleteBranch: Bool = true) async -> Bool {
        isBusyCodeGitOp = true
        defer { isBusyCodeGitOp = false }
        do {
            let res = try await codeTransport(local: isLocalCodeProject(projectId))
                .mergeCodeGitPR(projectId: projectId, threadId: threadId, number: number, method: method, deleteBranch: deleteBranch)
            if let pr = res.pr {
                storeCodeGitPR(CodeGitPRStatusResponse(available: true, pr: pr, error: nil), projectId: projectId, threadId: threadId)
            } else {
                await refreshCodeGitPR(projectId: projectId, threadId: threadId)
            }
            await refreshCodeGitStatus(projectId: projectId, threadId: threadId)
            showInfo(L("Merged PR."))
            return true
        } catch {
            showError(L("Couldn't merge PR. %@", error.localizedDescription))
            return false
        }
    }

    public func removeCodeWorktree(projectId: String, worktreePath: String, branch: String?, deleteBranch: Bool, force: Bool = false) async -> Bool {
        isBusyCodeGitOp = true
        defer { isBusyCodeGitOp = false }
        do {
            let res = try await codeTransport(local: isLocalCodeProject(projectId))
                .removeCodeWorktree(projectId: projectId, worktreePath: worktreePath, branch: branch, deleteBranch: deleteBranch, force: force)
            if let git = res.git { storeCodeGitStatus(git, projectId: projectId, threadId: nil) }
            await refreshCodeStateQuietly()
            showInfo(deleteBranch ? L("Removed worktree and branch.") : L("Removed worktree."))
            return true
        } catch {
            showError(L("Couldn't remove worktree. %@", error.localizedDescription))
            return false
        }
    }

    public func applyCodeWorktree(projectId: String, threadId: String?, worktreePath: String, targetBranch: String? = nil, mode: String = "merge") async -> Bool {
        isBusyCodeGitOp = true
        defer { isBusyCodeGitOp = false }
        do {
            let res = try await codeTransport(local: isLocalCodeProject(projectId))
                .applyCodeWorktree(projectId: projectId, threadId: threadId, worktreePath: worktreePath, targetBranch: targetBranch, mode: mode)
            if let git = res.git { storeCodeGitStatus(git, projectId: projectId, threadId: threadId) }
            showInfo(L("Applied worktree changes to main checkout."))
            return true
        } catch {
            showError(L("Couldn't apply worktree changes. %@", error.localizedDescription))
            return false
        }
    }

    // MARK: - Workspace File Tree & File Reader Jump

    public func workspaceTreeKey(projectId: String, threadId: String?, path: String) -> String {
        "\(projectId)|\(threadId ?? "")|\(path)"
    }

    public func loadCodeWorkspaceTree(projectId: String, threadId: String?, path: String = "") async {
        let key = workspaceTreeKey(projectId: projectId, threadId: threadId, path: path)
        codeWorkspaceTreeLoadingKeys.insert(key)
        codeWorkspaceTreeErrorByKey.removeValue(forKey: key)
        isLoadingCodeTree = !codeWorkspaceTreeLoadingKeys.isEmpty
        defer {
            codeWorkspaceTreeLoadingKeys.remove(key)
            isLoadingCodeTree = !codeWorkspaceTreeLoadingKeys.isEmpty
        }
        do {
            let res = try await codeTransport(local: true)
                .fetchCodeWorkspaceTree(projectId: projectId, threadId: threadId, path: path.isEmpty ? nil : path)
            guard !Task.isCancelled else { return }
            codeWorkspaceTreeByKey[key] = res.entries
            codeWorkspaceTreeErrorByKey.removeValue(forKey: key)
        } catch is CancellationError {
            // Superseded by project/thread switch.
        } catch let urlError as URLError where urlError.code == .cancelled {
            // Superseded by project/thread switch.
        } catch {
            if codeWorkspaceTreeByKey[key] == nil {
                codeWorkspaceTreeErrorByKey[key] = error.localizedDescription
            }
        }
    }

    public func openCodeFileInReader(projectId: String, threadId: String?, path: String, line: Int? = nil) {
        codePendingFileViewer = CodeFileOpenRequest(
            projectId: projectId,
            threadId: threadId,
            path: path,
            line: line,
            isLocal: isLocalCodeProject(projectId)
        )
    }

    public func insertReviewCommentIntoComposer(path: String, lineRange: String?, diffSnippet: String?, instruction: String) {
        let loc = lineRange.map { "\(path):\($0)" } ?? path
        var parts = [L("Change request for `%1$@`: %2$@", loc, instruction.trimmingCharacters(in: .whitespacesAndNewlines))]
        if let snippet = diffSnippet?.trimmingCharacters(in: .whitespacesAndNewlines), !snippet.isEmpty {
            let trimmed = String(snippet.prefix(1200))
            parts.append("```diff\n\(trimmed)\n```")
        }
        let block = parts.joined(separator: "\n")
        if codeComposerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            codeComposerText = block
        } else {
            codeComposerText += "\n\n" + block
        }
        showInfo(L("Added review comment to composer."))
    }

    // MARK: - Interactive Multi-Tab ANSI Terminal

    public func terminalTabs(projectId: String, threadId: String?) -> [CodeTerminalTab] {
        let scope = codeTerminalKey(projectId: projectId, threadId: threadId)
        if let tabs = codeTerminalTabsByScope[scope], !tabs.isEmpty {
            return tabs
        }
        return [CodeTerminalTab(id: "default", title: L("Terminal 1"), sessionKey: scope)]
    }

    public func activeTerminalSessionKey(projectId: String, threadId: String?) -> String {
        let scope = codeTerminalKey(projectId: projectId, threadId: threadId)
        let tabs = terminalTabs(projectId: projectId, threadId: threadId)
        if let activeId = activeCodeTerminalTabByScope[scope],
           let found = tabs.first(where: { $0.id == activeId }) {
            return found.sessionKey
        }
        return tabs[0].sessionKey
    }

    public func selectTerminalTab(_ tabId: String, projectId: String, threadId: String?) {
        let scope = codeTerminalKey(projectId: projectId, threadId: threadId)
        activeCodeTerminalTabByScope[scope] = tabId
    }

    public func createAdditionalTerminalTab(projectId: String, threadId: String?) async {
        let scope = codeTerminalKey(projectId: projectId, threadId: threadId)
        var tabs = terminalTabs(projectId: projectId, threadId: threadId)
        let nextIndex = tabs.count + 1
        let tabId = UUID().uuidString
        let sessionKey = "\(scope)#\(tabId)"
        let tab = CodeTerminalTab(id: tabId, title: L("Terminal %@", nextIndex), sessionKey: sessionKey)
        tabs.append(tab)
        codeTerminalTabsByScope[scope] = tabs
        activeCodeTerminalTabByScope[scope] = tabId
        await ensureCodeTerminalSession(sessionKey: sessionKey, projectId: projectId, threadId: threadId, cols: 100, rows: 28)
    }

    public func closeTerminalTab(_ tabId: String, projectId: String, threadId: String?) async {
        let scope = codeTerminalKey(projectId: projectId, threadId: threadId)
        var tabs = terminalTabs(projectId: projectId, threadId: threadId)
        guard let idx = tabs.firstIndex(where: { $0.id == tabId }) else { return }
        let removed = tabs.remove(at: idx)
        await closeCodeTerminalSession(sessionKey: removed.sessionKey, projectId: projectId)
        if tabs.isEmpty {
            codeTerminalTabsByScope.removeValue(forKey: scope)
            activeCodeTerminalTabByScope.removeValue(forKey: scope)
        } else {
            codeTerminalTabsByScope[scope] = tabs
            if activeCodeTerminalTabByScope[scope] == tabId {
                activeCodeTerminalTabByScope[scope] = tabs[max(0, idx - 1)].id
            }
        }
    }

    public func ensureCodeTerminalSession(sessionKey: String, projectId: String, threadId: String?, cols: Int = 100, rows: Int = 28) async {
        if let existing = codeTerminalSessions[sessionKey], existing.running {
            return
        }
        await restartCodeTerminalSession(sessionKey: sessionKey, projectId: projectId, threadId: threadId, cols: cols, rows: rows)
    }

    public func restartCodeTerminalSession(sessionKey: String, projectId: String, threadId: String?, cols: Int = 100, rows: Int = 28) async {
        await closeCodeTerminalSession(sessionKey: sessionKey, projectId: projectId)
        do {
            let transport = try await codeTransport(local: isLocalCodeProject(projectId))
            let session = try await transport.createCodeTerminalSession(projectId: projectId, threadId: threadId, cols: max(20, cols), rows: max(6, rows))
            let stream = transport.streamCodeTerminalSession(sessionId: session.id)
            codeTerminalSessions[sessionKey] = session
            codeTerminalScreens[sessionKey] = TerminalScreen(columns: session.cols, rows: session.rows)
            publishTerminalSnapshot(forKey: sessionKey)
            let sid = session.id
            let task = Task { [weak self] in
                for await ev in stream {
                    guard let self, !Task.isCancelled else { break }
                    if let raw = ev.data, !raw.isEmpty {
                        self.codeTerminalScreens[sessionKey]?.write(raw)
                        self.publishTerminalSnapshot(forKey: sessionKey)
                    }
                    if ev.type == "exit" {
                        if var s = self.codeTerminalSessions[sessionKey], s.id == sid {
                            s.running = false
                            s.exitCode = ev.exitCode
                            self.codeTerminalSessions[sessionKey] = s
                        }
                    }
                }
                guard let self, !Task.isCancelled, var s = self.codeTerminalSessions[sessionKey], s.id == sid, s.running else {
                    return
                }
                s.running = false
                self.codeTerminalSessions[sessionKey] = s
                self.codeTerminalScreens[sessionKey]?.write(L("\r\nTerminal disconnected. Click ↻ to restart.\r\n"))
                self.publishTerminalSnapshot(forKey: sessionKey)
            }
            codeTerminalStreamTasks[sessionKey] = task
        } catch {
            let message = L("Couldn't open terminal session. %@", error.localizedDescription)
            codeTerminalOutputs[sessionKey] = message
            showError(message)
        }
    }

    public func sendCodeTerminalInput(sessionKey: String, projectId: String, data: String) async {
        guard let session = codeTerminalSessions[sessionKey] else { return }
        do {
            try await codeTransport(local: isLocalCodeProject(projectId)).sendCodeTerminalInput(sessionId: session.id, data: data)
        } catch {
            showError(L("Couldn't send terminal input. %@", error.localizedDescription))
        }
    }

    public func resizeCodeTerminalSession(sessionKey: String, projectId: String, cols: Int, rows: Int) async {
        let clampedCols = max(20, min(300, cols))
        let clampedRows = max(6, min(120, rows))
        guard let session = codeTerminalSessions[sessionKey], session.running else { return }
        if codeTerminalScreens[sessionKey]?.columns == clampedCols && codeTerminalScreens[sessionKey]?.rows == clampedRows {
            return
        }
        codeTerminalScreens[sessionKey]?.resize(columns: clampedCols, rows: clampedRows)
        publishTerminalSnapshot(forKey: sessionKey)
        try? await codeTransport(local: isLocalCodeProject(projectId))
            .resizeCodeTerminalSession(sessionId: session.id, cols: clampedCols, rows: clampedRows)
    }

    public func clearCodeTerminalOutput(sessionKey: String) {
        if let session = codeTerminalSessions[sessionKey] {
            let cols = codeTerminalScreens[sessionKey]?.columns ?? session.cols
            let rows = codeTerminalScreens[sessionKey]?.rows ?? session.rows
            codeTerminalScreens[sessionKey] = TerminalScreen(columns: cols, rows: rows)
        }
        publishTerminalSnapshot(forKey: sessionKey)
    }

    public func closeCodeTerminalSession(sessionKey: String, projectId: String) async {
        codeTerminalStreamTasks.removeValue(forKey: sessionKey)?.cancel()
        codeTerminalScreens.removeValue(forKey: sessionKey)
        codeTerminalStyledLines.removeValue(forKey: sessionKey)
        codeTerminalCursorByKey.removeValue(forKey: sessionKey)
        guard let session = codeTerminalSessions.removeValue(forKey: sessionKey) else { return }
        try? await codeTransport(local: isLocalCodeProject(projectId)).closeCodeTerminalSession(sessionId: session.id)
    }

    func publishTerminalSnapshot(forKey key: String) {
        guard let screen = codeTerminalScreens[key] else {
            codeTerminalOutputs[key] = ""
            codeTerminalStyledLines[key] = []
            return
        }
        codeTerminalOutputs[key] = screen.text
        codeTerminalStyledLines[key] = screen.styledLines()
        codeTerminalMouseModeByKey[key] = screen.mouseTrackingMode
        codeTerminalSGRMouseByKey[key] = screen.sgrMouseMode
        codeTerminalCursorByKey[key] = CodeTerminalCursorState(
            row: screen.cursorRow,
            column: screen.cursorColumn,
            visible: screen.cursorVisible,
            columns: screen.columns,
            rows: screen.rows,
            isAlternateScreen: screen.isAlternateScreen
        )
        detectPreviewURLFromTerminal(key: key, text: screen.text)
    }

    public func sendTerminalOutputToAgent(sessionKey: String) {
        let raw = (codeTerminalOutputs[sessionKey] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            showInfo(L("No terminal output to send."))
            return
        }
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
        let tail = lines.suffix(60).joined(separator: "\n")
        let snippet = L("Please check this terminal output:\n```\n%@\n```", tail)
        if codeComposerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            codeComposerText = snippet
        } else {
            codeComposerText += "\n\n" + snippet
        }
        showInfo(L("Added terminal output to composer."))
    }

    // MARK: - Skills, Harness Config (MCP / AGENTS.md), Project Scripts & Bridge Health

    public func refreshCodeSkills(projectId: String? = nil) async {
        let isLocal = projectId.map { isLocalCodeProject($0) } ?? (localBridgeOnline || selectedCodeTarget == .local)
        do {
            codeSkills = try await codeTransport(local: isLocal).fetchCodeSkills(projectId: projectId)
        } catch {
            // Keep previously loaded skills
        }
    }

    public func saveCodeSkill(name: String, description: String, content: String, projectId: String? = nil) async -> Bool {
        let isLocal = projectId.map { isLocalCodeProject($0) } ?? (localBridgeOnline || selectedCodeTarget == .local)
        do {
            _ = try await codeTransport(local: isLocal).saveCodeSkill(name: name, description: description, content: content, projectId: projectId)
            await refreshCodeSkills(projectId: projectId)
            showInfo(L("Saved skill /%@.", name))
            return true
        } catch {
            showError(L("Couldn't save skill. %@", error.localizedDescription))
            return false
        }
    }

    public func deleteCodeSkill(name: String, projectId: String? = nil) async -> Bool {
        let isLocal = projectId.map { isLocalCodeProject($0) } ?? (localBridgeOnline || selectedCodeTarget == .local)
        do {
            try await codeTransport(local: isLocal).deleteCodeSkill(name: name, projectId: projectId)
            await refreshCodeSkills(projectId: projectId)
            showInfo(L("Deleted skill /%@.", name))
            return true
        } catch {
            showError(L("Couldn't delete skill. %@", error.localizedDescription))
            return false
        }
    }

    public func refreshCodeHarnessConfig(projectId: String? = nil, local: Bool = true) async {
        isLoadingCodeHarnessConfig = true
        defer { isLoadingCodeHarnessConfig = false }
        do {
            codeHarnessConfig = try await codeTransport(local: true).fetchCodeHarnessConfig(projectId: projectId)
        } catch {
            // Keep cached harness config if local daemon is unavailable.
        }
    }

    public func saveCodeHarnessConfig(
        projectId: String? = nil,
        agentsMd: String? = nil,
        projectAgentsMd: String? = nil,
        mcpServers: [CodeMCPServerConfig]? = nil,
        hooks: [CodeHarnessHook]? = nil,
        permissionRules: [CodeHarnessPermissionRule]? = nil,
        autoCompactEnabled: Bool? = nil,
        autoCompactTokens: Int? = nil,
        networkSandbox: String? = nil,
        local: Bool = true
    ) async -> Bool {
        do {
            codeHarnessConfig = try await codeTransport(local: true).saveCodeHarnessConfig(
                projectId: projectId,
                agentsMd: agentsMd,
                projectAgentsMd: projectAgentsMd,
                mcpServers: mcpServers,
                hooks: hooks,
                permissionRules: permissionRules,
                autoCompactEnabled: autoCompactEnabled,
                autoCompactTokens: autoCompactTokens,
                networkSandbox: networkSandbox
            )
            showInfo(L("Saved harness configuration (AGENTS.md & MCP servers)."))
            return true
        } catch {
            showError(L("Failed to save harness configuration: %@", error.localizedDescription))
            return false
        }
    }

    public func refreshCodeProjectScripts(projectId: String) async {
        do {
            codeProjectScriptsByProject[projectId] = try await codeTransport(local: isLocalCodeProject(projectId))
                .fetchCodeProjectScripts(projectId: projectId)
        } catch {
            if let fromProject = codeProjects.first(where: { $0.id == projectId })?.scripts {
                codeProjectScriptsByProject[projectId] = fromProject
            }
        }
    }

    public func saveCodeProjectScripts(projectId: String, scripts: [CodeProjectScript]) async -> Bool {
        do {
            let saved = try await codeTransport(local: isLocalCodeProject(projectId))
                .saveCodeProjectScripts(projectId: projectId, scripts: scripts)
            codeProjectScriptsByProject[projectId] = saved
            await refreshCodeStateQuietly()
            showInfo(L("Saved project scripts."))
            return true
        } catch {
            showError(L("Couldn't save script. %@", error.localizedDescription))
            return false
        }
    }

    public func runCodeProjectScript(projectId: String, scriptId: String, threadId: String?) async {
        do {
            let res = try await codeTransport(local: isLocalCodeProject(projectId))
                .runCodeProjectScript(projectId: projectId, scriptId: scriptId, threadId: threadId)
            if let tid = threadId ?? selectedCodeThread?.id {
                let msg = CodeMessage(
                    id: "cmsg-script-\(UUID().uuidString)",
                    threadId: tid,
                    role: "assistant",
                    content: "",
                    blocks: [res.block],
                    model: selectedCodeModel,
                    executionTarget: isLocalCodeProject(projectId) ? .local : selectedCodeTarget,
                    createdAt: ISO8601DateFormatter().string(from: Date())
                )
                appendCodeMessages([msg], threadId: tid)
            }
            showInfo(res.exitCode == 0 ? L("Script finished.") : L("Script exited with code %@.", res.exitCode))
        } catch {
            showError(L("Couldn't run script. %@", error.localizedDescription))
        }
    }

    public func refreshCodeDaemonHealth() async {
        if let localHealth = try? await codeTransport(local: true).fetchCodeDaemonHealth() {
            localBridgeHealth = localHealth
        }
    }

    public var isLocalBridgeOutdated: Bool {
        let ver = localBridgeHealth?.version ?? localCodeDaemonVersion
        guard let ver, !ver.isEmpty else { return false }
        return ver.compare(Self.minimumSupportedDaemonVersion, options: .numeric) == .orderedAscending
    }

    // MARK: - FTS5 Search & Background Notifications

    func syncCodeSearchAndApprovalRulesFromState() {
        store.indexCodeThreadsAsync(codeThreads.filter { !$0.isSideChat })
        var mergedRules: [CodeApprovalRule] = []
        var seen = Set<String>()
        for r in (localCodeState?.approvalRules ?? []) {
            if seen.insert(r.id).inserted { mergedRules.append(r) }
        }
        if !mergedRules.isEmpty {
            codeApprovalRules = mergedRules
        }
    }

    public func runCodeFullTextSearch(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            codeSearchHits = []
            return
        }
        codeSearchHits = (try? store.searchCode(query: trimmed, limit: 30)) ?? []
    }

    func emitCodeNotificationIfBackground(
        kind: CodeNotificationEvent.Kind,
        threadId: String,
        title: String,
        subtitle: String? = nil,
        body: String
    ) {
        guard isCodeNotificationEnabled(for: kind) else { return }
        let viewingThisThread: Bool = {
            #if os(macOS)
            // A side chat is in view while its panel shows it beside its thread.
            if let side = codeThreads.first(where: { $0.id == threadId }), side.isSideChat {
                return NSApp.isActive && appMode == .code && isCodeSideChatShown
                    && selectedCodeThread?.id == side.parentThreadId
            }
            return NSApp.isActive && appMode == .code && selectedCodeThread?.id == threadId
            #else
            return UIApplication.shared.applicationState == .active && appMode == .code && isCodeThreadOnScreen && selectedCodeThread?.id == threadId
            #endif
        }()
        // Always notify on approval/question/handoff when app is inactive or another thread is focused.
        guard !viewingThisThread else { return }
        codeOnNotificationEvent?(CodeNotificationEvent(kind: kind, threadId: threadId, title: title, subtitle: subtitle, body: body))
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
