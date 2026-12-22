import Foundation
import UniformTypeIdentifiers
import MorphCore
#if os(macOS)
import AppKit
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
            if targetKey.hasPrefix("thread:") {
                syncCodeOverviewContentForSideChat(threadId: String(targetKey.dropFirst("thread:".count)))
            }
        }
    }

    func saveCurrentCodeDraft() {
        let key = currentCodeDraftKey
        var pendingModel: String?
        var pendingEffort: CodeReasoningEffort?
        if let thread = selectedCodeThread,
           codeLiveRuns[thread.id] != nil,
           CodeModelSwitch.differs(
               activeModel: thread.model,
               activeEffort: thread.reasoningEffort,
               selectedModel: selectedCodeModel,
               selectedEffort: selectedCodeEffort,
               options: availableCodeModels(forThreadId: thread.id)
           ) {
            pendingModel = selectedCodeModel
            pendingEffort = selectedCodeEffort
        }
        let prompt = unobservedCodeComposerPrompt
        let draft = CodeComposerDraft(
            text: prompt,
            attachments: codeComposerAttachments,
            quotes: codeComposerQuotes,
            voiceDictated: codeComposerVoiceDictated && prompt.hasNonWhitespaceContent,
            pendingModel: pendingModel,
            pendingEffort: pendingEffort
        )
        storeCodeDraft(draft, forKey: key)
    }

    /// Compares drafts without byte-comparing multi-MB `dataBase64` image payloads on every keystroke.
    private static func codeDraftsFastEqual(_ lhs: CodeComposerDraft?, _ rhs: CodeComposerDraft) -> Bool {
        guard let lhs else { return false }
        guard lhs.voiceDictated == rhs.voiceDictated,
              lhs.pendingModel == rhs.pendingModel,
              lhs.pendingEffort == rhs.pendingEffort,
              lhs.text.isByteEqual(to: rhs.text),
              lhs.quotes == rhs.quotes,
              lhs.attachments.count == rhs.attachments.count else {
            return false
        }
        for (a, b) in zip(lhs.attachments, rhs.attachments) {
            if a.id != b.id
                || a.name != b.name
                || a.mimeType != b.mimeType
                || a.path != b.path
                || a.url != b.url
                || a.sizeBytes != b.sizeBytes
                || a.dataBase64?.utf8.count != b.dataBase64?.utf8.count {
                return false
            }
        }
        return true
    }

    /// Keeps a screen's draft in memory and on disk, text and quotes; attachments stay in memory only.
    func storeCodeDraft(_ draft: CodeComposerDraft, forKey key: String) {
        let existing = codeDraftsByKey[key]
        if draft.isEmpty {
            guard existing != nil else { return }
            codeDraftsByKey.removeValue(forKey: key)
            store.saveCodeDraftAsync(key: key, text: "")
            if !(existing?.quotes.isEmpty ?? true) {
                store.saveCodeDraftQuotesAsync(key: key, quotes: [])
            }
            if key.hasPrefix("thread:") {
                syncCodeOverviewContentForSideChat(threadId: String(key.dropFirst("thread:".count)))
            }
            return
        }
        if !Self.codeDraftsFastEqual(existing, draft) {
            codeDraftsByKey[key] = draft
        }
        if !(existing?.text.isByteEqual(to: draft.text) ?? false) {
            store.saveCodeDraftAsync(key: key, text: draft.text)
        }
        if (existing?.quotes ?? []) != draft.quotes {
            store.saveCodeDraftQuotesAsync(key: key, quotes: draft.quotes)
        }
        if key.hasPrefix("thread:") {
            syncCodeOverviewContentForSideChat(threadId: String(key.dropFirst("thread:".count)))
        }
    }

    func restoreCurrentCodeDraft() {
        let key = currentCodeDraftKey
        let draft = codeDraftsByKey[key] ?? CodeComposerDraft()
        setCodeComposerInputProgrammatically(CodeComposerInput(prompt: draft.text, skills: codeSkills))
        assignIfChanged(\.codeComposerAttachments, draft.attachments)
        assignIfChanged(\.codeComposerQuotes, draft.quotes)
        assignIfChanged(\.codeComposerVoiceDictated, draft.voiceDictated)
    }

    public func clearCurrentCodeDraft() {
        let key = currentCodeDraftKey
        let hadQuotes = !(codeDraftsByKey[key]?.quotes.isEmpty ?? true)
        codeDraftsByKey.removeValue(forKey: key)
        store.saveCodeDraftAsync(key: key, text: "")
        if hadQuotes {
            store.saveCodeDraftQuotesAsync(key: key, quotes: [])
        }
        if key.hasPrefix("thread:") {
            syncCodeOverviewContentForSideChat(threadId: String(key.dropFirst("thread:".count)))
        }
    }

    /// Empties the composer for a request that is on its way, along with the draft kept for this screen. Sending
    /// from the new-thread screen moves to the new thread without saving the draft again, so a kept draft would
    /// come back the next time the member opens a new thread.
    func clearSentCodeComposer() {
        codeComposerText = ""
        codeComposerAttachments = []
        codeComposerQuotes = []
        codeComposerVoiceDictated = false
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
        guard !loadingOlderCodeThreadIds.contains(threadId) else { return }
        guard codeThreadHasMoreByThread[threadId] == true else { return }
        guard let oldestId = unobservedCodeMessages(for: threadId).first?.id else { return }
        let isLocal = isLocalCodeThread(threadId)
        let mutGen = codeMessageMutationSeq[threadId] ?? 0
        setCodeThreadLoadingOlder(true, for: threadId)
        var shouldReloadLatest = false
        defer { setCodeThreadLoadingOlder(false, for: threadId) }
        do {
            let res = try await codeTransport(local: isLocal)
                .fetchCodeMessagesPage(threadId: threadId, before: oldestId, limit: 80)
            guard !Task.isCancelled,
                  !pendingDeletedCodeThreadIds.contains(threadId),
                  codeThread(id: threadId) != nil else {
                return
            }
            if res.cursorInvalidated == true {
                shouldReloadLatest = true
            } else {
                guard unobservedCodeMessages(for: threadId).first?.id == oldestId,
                      (codeMessageMutationSeq[threadId] ?? 0) == mutGen else {
                    return
                }
                var current = unobservedCodeMessages(for: threadId)
                let existingIds = Set(current.map(\.id))
                let prepended = res.messages.filter { !existingIds.contains($0.id) }
                current.insert(contentsOf: prepended, at: 0)
                setCodeMessages(current, for: threadId)
                codeThreadHasMoreByThread[threadId] = res.hasMore ?? false
                let resolvedTotal = res.totalCount ?? current.count
                codeThreadTotalCountByThread[threadId] = resolvedTotal
                codeThreadOmittedOlderCountByThread[threadId] = max(0, resolvedTotal - current.count)
                store.cacheCodeMessagesAsync(current, threadId: threadId)
                if !prepended.isEmpty {
                    store.indexCodeMessagesAsync(threadId: threadId, projectId: res.thread.projectId, threadTitle: res.thread.title, messages: prepended)
                }
            }
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            if !pendingDeletedCodeThreadIds.contains(threadId) {
                showError(L("Couldn't load earlier messages. %@", error.localizedDescription))
            }
            return
        }
        if shouldReloadLatest {
            setCodeThreadLoadingOlder(false, for: threadId)
            await loadCodeMessages(threadId: threadId, force: true)
        }
    }

    public func toggleCodeThreadPinned(id: String) async {
        guard var thread = codeThread(id: id) else { return }
        let isLocal = isLocalCodeThread(id)
        let previousPinned = thread.pinned
        let nextPinned = !thread.isPinned
        let overlayRev = beginThreadFieldOverlay(id: id, isLocal: isLocal) { overlay, rev in
            overlay.pinned = .set(nextPinned, rev: rev)
        }
        thread.pinned = nextPinned
        applyThreadUpdateInMemory(thread, isLocal: isLocal)
        do {
            let updated = try await codeTransport(local: isLocal).updateCodeThreadPinned(threadId: id, pinned: nextPinned)
            completeThreadFieldOverlay(id: id, rev: overlayRev, isLocal: isLocal, succeeded: true)
            guard !pendingDeletedCodeThreadIds.contains(id) else {
                return
            }
            applyThreadUpdateInMemory(updated, isLocal: isLocal, insertIfMissing: false)
        } catch {
            completeThreadFieldOverlay(id: id, rev: overlayRev, isLocal: isLocal, succeeded: false)
            rollbackCodeThread(id: id, isLocal: isLocal) { current in
                var copy = current
                copy.pinned = previousPinned
                return copy
            }
            rebuildCodeCaches()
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
            } else if let usage = res.usage, var thread = codeThread(id: threadId) {
                thread.usage = usage
                applyThreadUpdateInMemory(thread, isLocal: isLocal)
            }
            await loadCodeMessages(threadId: threadId)
            showInfo(L("Compacted thread to free up context."))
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
            setCodeMessages(res.messages, for: res.thread.id)
            await refreshCodeState()
            await selectCodeThread(res.thread)
            if createWorktree, let br = res.thread.branch {
                showInfo(L("Forked thread into new worktree (%@).", br))
            } else if res.excludedRunningTurn == true {
                showInfo(L("Forked completed turns into a new thread. The running task stays in the original thread."))
            } else if res.nativeFork == true {
                showInfo(L("Forked thread with context preserved."))
            } else {
                showInfo(L("Forked into a new thread."))
            }
        } catch {
            showError(L("Couldn't fork thread. %@", error.localizedDescription))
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
        let localApproval = true
        // Optimistic removal from pending approvals & live run with targeted rollback on failure.
        let removedApproval = localCodeState?.approvals.first(where: { $0.id == id })
        let liveTid = threadId ?? removedApproval?.threadId
        guard !pendingDecidedApprovalIds.contains(id) else { return }
        if let liveTid { codeLiveRuns[liveTid]?.setApprovalDismissed(true, id: id) }
        beginPendingApprovalDecision(id: id)
        localCodeState = localCodeState?.removingApproval(id)
        do {
            let res = try await codeTransport(local: localApproval).decideCodeApprovalWithThread(
                id: id,
                decision: decision,
                reason: reason?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                prefix: prefix?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                scope: scope,
                targetAccessMode: nil,
                clearContext: nil
            )
            completePendingApprovalDecision(id: id, isLocal: localApproval, succeeded: true)
            applyApprovalDecisionResponse(res, isLocal: localApproval)
            Task { [weak self] in
                await self?.refreshCodeStateQuietly()
                await self?.refreshCodeApprovalRules()
            }
            switch decision {
            case "denied":
                showInfo(reason?.isEmpty == false ? L("Denied execution with feedback.") : L("Denied execution request."))
            case "allow_prefix":
                showInfo(L("Added command pattern to allow rules and approved execution."))
            default:
                showInfo(L("Execution approved."))
            }
        } catch {
            completePendingApprovalDecision(id: id, isLocal: localApproval, succeeded: false)
            let threadDeleted = liveTid.map { pendingDeletedCodeThreadIds.contains($0) } ?? false
            if let removedApproval, !threadDeleted {
                localCodeState = localCodeState?.restoringApproval(removedApproval)
            }
            if let liveTid, !threadDeleted {
                codeLiveRuns[liveTid]?.setApprovalDismissed(false, id: id)
            }
            rebuildCodeCaches()
            showError(L("Couldn't process approval. %@", error.localizedDescription))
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
            let rule = try await codeTransport(local: true).createCodeApprovalRule(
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
        _ = try? await codeTransport(local: true).deleteCodeApprovalRule(id: id)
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
        let isLocal = isLocalCodeProject(projectId)
        let scope = CodeGitHistoryScope(projectId: projectId, threadId: threadId, base: base)
        let request = UUID()
        codeGitBranchDiffRequests[projectId] = request
        codeGitBranchDiffs = codeGitBranchDiffs.filter { $0.key.projectId != projectId }
        do {
            let diff = try await codeTransport(local: isLocal)
                .fetchCodeGitBranchDiff(projectId: projectId, threadId: threadId, base: base)
            guard !Task.isCancelled,
                  codeGitBranchDiffRequests[projectId] == request else {
                return
            }
            codeGitBranchDiffs[scope] = diff
        } catch {
            guard !Task.isCancelled, codeGitBranchDiffRequests[projectId] == request else { return }
            showError(error.localizedDescription)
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
        guard !trimmed.isEmpty, selectedCodeRepoId(for: projectId) == nil else { return false }
        let isLocal = isLocalCodeProject(projectId)
        do {
            let transport = try await codeTransport(local: isLocal)
            guard selectedCodeRepoId(for: projectId) == nil else { return false }
            let res = try await transport.commitCodeGit(projectId: projectId, threadId: threadId, message: trimmed, amend: amend)
            await refreshCodeGitStatus(projectId: projectId, threadId: threadId)
            let shortSHA = res.commit.map { " (\($0))" } ?? ""
            showInfo(amend ? L("Amended last commit%@.", shortSHA) : L("Committed%@.", shortSHA))
            return true
        } catch {
            showError(L("Couldn't commit. %@", error.localizedDescription))
            return false
        }
    }

    public func refreshCodeGitPR(projectId: String, threadId: String?) async {
        let isLocal = isLocalCodeProject(projectId)
        let key = "\(projectId)|\(threadId ?? "")"
        codeGitPRTasks[key]?.cancel()
        codeGitPRSeq[key, default: 0] &+= 1
        let seq = codeGitPRSeq[key]!
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.codeGitPRSeq[key] == seq {
                    self.codeGitPRTasks.removeValue(forKey: key)
                }
            }
            do {
                let status = try await self.codeTransport(local: isLocal)
                    .fetchCodeGitPR(projectId: projectId, threadId: threadId)
                guard !Task.isCancelled,
                      self.codeGitPRSeq[key] == seq else {
                    return
                }
                self.storeCodeGitPR(status, projectId: projectId, threadId: threadId)
            } catch {
                // gh unavailable or offline
            }
        }
        codeGitPRTasks[key] = task
        await task.value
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
        let isLocal = isLocalCodeProject(projectId)
        codeTreeLoadSeq[key, default: 0] &+= 1
        let seq = codeTreeLoadSeq[key]!
        codeTreeLoadingCounts[key, default: 0] += 1
        codeWorkspaceTreeLoadingKeys.insert(key)
        codeWorkspaceTreeErrorByKey.removeValue(forKey: key)
        isLoadingCodeTree = !codeWorkspaceTreeLoadingKeys.isEmpty
        defer {
            let remaining = (codeTreeLoadingCounts[key] ?? 1) - 1
            if remaining <= 0 {
                codeTreeLoadingCounts.removeValue(forKey: key)
                codeWorkspaceTreeLoadingKeys.remove(key)
            } else {
                codeTreeLoadingCounts[key] = remaining
            }
            isLoadingCodeTree = !codeWorkspaceTreeLoadingKeys.isEmpty
        }
        do {
            let res = try await codeTransport(local: isLocal)
                .fetchCodeWorkspaceTree(projectId: projectId, threadId: threadId, path: path.isEmpty ? nil : path)
            guard !Task.isCancelled,
                  codeTreeLoadSeq[key] == seq else {
                return
            }
            codeWorkspaceTreeByKey[key] = res.entries
            codeWorkspaceTreeErrorByKey.removeValue(forKey: key)
        } catch is CancellationError {
            // Superseded by project/thread switch.
        } catch let urlError as URLError where urlError.code == .cancelled {
            // Superseded by project/thread switch.
        } catch {
            if codeTreeLoadSeq[key] == seq {
                codeWorkspaceTreeByKey.removeValue(forKey: key)
                codeWorkspaceTreeErrorByKey[key] = error.localizedDescription
            }
        }
    }

    /// Open in the thread's resizable inspector. File-tree previews replace the previous preview tab.
    public func openCodeFileInReader(projectId: String, threadId: String?, path: String, line: Int? = nil, preview: Bool = false) {
        let request = CodeFileOpenRequest(
            projectId: projectId,
            threadId: threadId,
            path: path,
            line: line,
            isLocal: isLocalCodeProject(projectId)
        )
        openCodeInspectorFile(request, preview: preview)
    }

    public func insertReviewCommentIntoComposer(path: String, lineRange: String?, diffSnippet: String?, instruction: String) {
        let loc = lineRange.map { "\(path):\($0)" } ?? path
        var parts = [L("Change request for `%1$@`: %2$@", loc, instruction.trimmingCharacters(in: .whitespacesAndNewlines))]
        if let snippet = diffSnippet?.trimmingCharacters(in: .whitespacesAndNewlines), !snippet.isEmpty {
            let trimmed = String(snippet.prefix(1200))
            parts.append("```diff\n\(trimmed)\n```")
        }
        let block = parts.joined(separator: "\n")
        let existingPrompt = unobservedCodeComposerPrompt
        if !existingPrompt.hasNonWhitespaceContent {
            codeComposerText = block
        } else {
            codeComposerText = existingPrompt + "\n\n" + block
        }
        saveCurrentCodeDraft()
        showInfo(L("Added review comment to composer."))
    }

    // MARK: - Interactive ANSI Terminal
    //
    // Each terminal tab in the right panel runs its own shell, keyed by `codeTerminalSessionKey(forTabId:...)`.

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
                        self.scheduleTerminalSnapshotPublish(forKey: sessionKey)
                    }
                    if ev.type == "exit" {
                        if var s = self.codeTerminalSessions[sessionKey], s.id == sid {
                            s.running = false
                            s.exitCode = ev.exitCode
                            self.codeTerminalSessions[sessionKey] = s
                        }
                        self.publishTerminalSnapshot(forKey: sessionKey)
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
            codeTerminalBox(for: sessionKey).output = message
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
        codeTerminalPublishTasks.removeValue(forKey: sessionKey)?.cancel()
        codeTerminalLastPublishAt.removeValue(forKey: sessionKey)
        codeTerminalLastPreviewDetectAt.removeValue(forKey: sessionKey)
        codeTerminalLinksCache.removeValue(forKey: sessionKey)
        codeTerminalSearchCache.removeValue(forKey: sessionKey)
        codeTerminalStreamTasks.removeValue(forKey: sessionKey)?.cancel()
        codeTerminalScreens.removeValue(forKey: sessionKey)
        codeTerminalBoxes.removeValue(forKey: sessionKey)
        guard let session = codeTerminalSessions.removeValue(forKey: sessionKey) else { return }
        try? await codeTransport(local: isLocalCodeProject(projectId)).closeCodeTerminalSession(sessionId: session.id)
    }

    /// Coalesces rapid PTY output bursts at ~30Hz (33 ms) so high-throughput builds do not serialize the
    /// entire scrollback buffer and re-render SwiftUI on every raw chunk.
    func scheduleTerminalSnapshotPublish(forKey key: String) {
        let now = Date()
        let minInterval: TimeInterval = 0.033
        if let last = codeTerminalLastPublishAt[key], now.timeIntervalSince(last) < minInterval {
            guard codeTerminalPublishTasks[key] == nil else { return }
            let remaining = max(0.001, minInterval - now.timeIntervalSince(last))
            let waitNs = UInt64((remaining * 1_000_000_000).rounded())
            codeTerminalPublishTasks[key] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: waitNs)
                guard !Task.isCancelled, let self else { return }
                self.codeTerminalPublishTasks.removeValue(forKey: key)
                self.publishTerminalSnapshot(forKey: key)
            }
            return
        }
        publishTerminalSnapshot(forKey: key)
    }

    func publishTerminalSnapshot(forKey key: String) {
        codeTerminalPublishTasks.removeValue(forKey: key)?.cancel()
        let now = Date()
        codeTerminalLastPublishAt[key] = now
        let box = codeTerminalBox(for: key)
        guard let screen = codeTerminalScreens[key] else {
            if !box.output.isEmpty { box.output = "" }
            if !box.styledLines.isEmpty { box.styledLines = [] }
            box.revision &+= 1
            return
        }
        let fullText = screen.text
        box.output = fullText
        box.styledLines = screen.styledLines()
        box.revision &+= 1
        if box.mouseMode != screen.mouseTrackingMode {
            box.mouseMode = screen.mouseTrackingMode
        }
        if box.sgrMouse != screen.sgrMouseMode {
            box.sgrMouse = screen.sgrMouseMode
        }
        let nextCursor = CodeTerminalCursorState(
            row: screen.cursorRow,
            column: screen.cursorColumn,
            visible: screen.cursorVisible,
            columns: screen.columns,
            rows: screen.rows,
            isAlternateScreen: screen.isAlternateScreen
        )
        if box.cursor != nextCursor {
            box.cursor = nextCursor
        }
        if let lastDetect = codeTerminalLastPreviewDetectAt[key], now.timeIntervalSince(lastDetect) < 0.5 {
            return
        }
        detectPreviewURLFromTerminal(key: key, text: fullText)
    }

    public func sendTerminalOutputToAgent(sessionKey: String) {
        let raw = (codeTerminalBoxes[sessionKey]?.output ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            showInfo(L("No terminal output to send."))
            return
        }
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
        let tail = lines.suffix(60).joined(separator: "\n")
        let snippet = L("Please check this terminal output:\n```\n%@\n```", tail)
        let existingPrompt = unobservedCodeComposerPrompt
        if !existingPrompt.hasNonWhitespaceContent {
            codeComposerText = snippet
        } else {
            codeComposerText = existingPrompt + "\n\n" + snippet
        }
        saveCurrentCodeDraft()
        showInfo(L("Added terminal output to composer."))
    }

    // MARK: - Skills, Harness Config (MCP / AGENTS.md), Project Scripts & Bridge Health

    public func refreshCodeSkills(projectId: String? = nil, force: Bool = false) async {
        let cacheKey = "\(projectId ?? "__global__"):local"
        if !force,
           let fetchedAt = codeSkillsFetchedAtByProject[cacheKey],
           Date().timeIntervalSince(fetchedAt) < 60 {
            return
        }
        do {
            codeSkills = try await codeTransport(local: true).fetchCodeSkills(projectId: projectId)
            codeSkillsFetchedAtByProject = [cacheKey: Date()]
        } catch {
            // Keep previously loaded skills
        }
    }

    public func refreshAccountSkills(projectId: String? = nil) async {
        isLoadingAccountSkills = true
        defer { isLoadingAccountSkills = false }
        if let localAccount = try? await codeTransport(local: true).fetchCodeSkills(
            projectId: nil,
            scope: "account",
            includeBody: true
        ) {
            accountSkills = localAccount.sorted { $0.effectiveSlug < $1.effectiveSlug }
        }
        let effectiveProjectId = projectId ?? selectedCodeThread?.projectId
        codeSkillsFetchedAtByProject.removeAll()
        await refreshCodeSkills(projectId: effectiveProjectId, force: true)
    }

    public func loadCodeSkillDetail(slug: String, allowReadOnly: Bool = false, projectId: String? = nil) async throws -> CodeSkillDetail {
        try await codeTransport(local: true).fetchCodeSkill(
            slug: slug,
            allowReadOnly: allowReadOnly,
            projectId: projectId
        )
    }

    @discardableResult
    public func saveAccountSkill(
        slug: String,
        description: String,
        body: String,
        autoInvoke: Bool? = nil,
        silentToast: Bool = false
    ) async -> CodeSkillDetail? {
        let normalizedSlug = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let saved = try await codeTransport(local: true).saveCodeSkill(
                slug: normalizedSlug,
                description: description.trimmingCharacters(in: .whitespacesAndNewlines),
                body: body,
                content: nil,
                shared: false,
                autoInvoke: autoInvoke
            )
            let item = saved.asItem
            if let idx = accountSkills.firstIndex(where: { $0.effectiveSlug == saved.slug }) {
                accountSkills[idx] = item
            } else {
                accountSkills.append(item)
                accountSkills.sort { $0.effectiveSlug < $1.effectiveSlug }
            }
            codeSkillsFetchedAtByProject.removeAll()
            await refreshCodeSkills(projectId: selectedCodeThread?.projectId, force: true)
            if !silentToast {
                showInfo(L("Saved skill /%@.", saved.slug))
            }
            return saved
        } catch {
            showError(L("Couldn't save skill. %@", error.localizedDescription))
            return nil
        }
    }

    @discardableResult
    public func setAccountSkillAutoInvoke(slug: String, autoInvoke: Bool) async -> Bool {
        let normalizedSlug = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSlug.isEmpty, !togglingSkillAutoInvokeSlugs.contains(normalizedSlug) else { return false }
        togglingSkillAutoInvokeSlugs.insert(normalizedSlug)
        defer { togglingSkillAutoInvokeSlugs.remove(normalizedSlug) }
        do {
            let updated = try await codeTransport(local: true).setCodeSkillAutoInvoke(slug: normalizedSlug, autoInvoke: autoInvoke)
            let item = updated.asItem
            if let idx = accountSkills.firstIndex(where: { $0.effectiveSlug == updated.slug }) {
                accountSkills[idx] = item
            }
            if updated.isAutoInvokeEnabled {
                showInfo(L("Enabled auto-invoke for /%@.", updated.slug))
            } else {
                showInfo(L("Set /%@ to manual invocation only.", updated.slug))
            }
            return true
        } catch {
            showError(L("Couldn't update auto-invoke. %@", error.localizedDescription))
            return false
        }
    }

    @discardableResult
    public func deleteAccountSkill(slug: String) async -> Bool {
        let normalizedSlug = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await codeTransport(local: true).deleteCodeSkill(slug: normalizedSlug)
            accountSkills.removeAll { $0.effectiveSlug == normalizedSlug }
            codeSkillsFetchedAtByProject.removeAll()
            await refreshCodeSkills(projectId: selectedCodeThread?.projectId, force: true)
            showInfo(L("Deleted skill /%@.", normalizedSlug))
            return true
        } catch {
            showError(L("Couldn't delete skill. %@", error.localizedDescription))
            return false
        }
    }

    public func refreshCodeHarnessConfig(projectId: String? = nil, local: Bool = true) async {
        isLoadingCodeHarnessConfig = true
        defer { isLoadingCodeHarnessConfig = false }
        if let cfg = try? await codeTransport(local: true).fetchCodeHarnessConfig(projectId: projectId) {
            codeHarnessConfig = cfg
        }
    }

    public func saveCodeHarnessConfig(
        projectId: String? = nil,
        agentsMd: String? = nil,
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
                mcpServers: mcpServers,
                hooks: hooks,
                permissionRules: permissionRules,
                autoCompactEnabled: autoCompactEnabled,
                autoCompactTokens: autoCompactTokens,
                networkSandbox: networkSandbox
            )
            showInfo(L("Saved Harness settings (AGENTS.md · Shared MCP) and synced to agy · Claude · Codex."))
            return true
        } catch {
            showError(L("Couldn't save Harness settings. %@", error.localizedDescription))
            return false
        }
    }

    /// Loads the project's effective config (project settings merged with the repository's `morph.json`) and keeps
    /// the script list in step with it. Returns false when the server has no config endpoint or the fetch fails.
    @discardableResult
    public func refreshCodeProjectConfig(projectId: String) async -> Bool {
        do {
            let config = try await codeTransport(local: isLocalCodeProject(projectId))
                .fetchCodeProjectConfig(projectId: projectId)
            codeProjectConfigByProject[projectId] = config
            codeProjectScriptsByProject[projectId] = config.scripts
            return true
        } catch {
            return false
        }
    }

    public func refreshCodeProjectScripts(projectId: String) async {
        // Servers without `/config` fall back to the plain script list.
        if await refreshCodeProjectConfig(projectId: projectId) { return }
        do {
            codeProjectScriptsByProject[projectId] = try await codeTransport(local: isLocalCodeProject(projectId))
                .fetchCodeProjectScripts(projectId: projectId)
        } catch {
            if let fromProject = codeCatalogIndex.project(id: projectId)?.scripts {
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
            openCodeScriptPreviewIfNeeded(projectId: projectId, scriptId: scriptId)
        } catch {
            showError(L("Couldn't run script. %@", error.localizedDescription))
        }
    }

    /// Opens the script's `previewUrl` in a browser tab when its `morph.json` entry asks for it.
    func openCodeScriptPreviewIfNeeded(projectId: String, scriptId: String) {
        guard let script = codeProjectScriptsByProject[projectId]?.first(where: { $0.id == scriptId }),
              script.autoOpenPreview == true,
              let url = script.previewUrl, !url.isEmpty else { return }
        let normalized = MorphWebPreviewView.normalizedURL(url)?.absoluteString ?? url
        codePreviewURLByProject[projectId] = normalized
        openCodeBrowserTab(url: normalized)
    }

    public func updateCodeProjectAutoCleanupWorktree(projectId: String, enabled: Bool) async {
        do {
            let res = try await codeTransport(local: isLocalCodeProject(projectId))
                .updateCodeProjectConfig(projectId: projectId, patch: CodeProjectConfigPatch(autoCleanupWorktreeOnSettle: enabled))
            codeProjectConfigByProject[projectId] = res.config
            codeProjectScriptsByProject[projectId] = res.config.scripts
        } catch {
            showError(L("Couldn't update project settings. %@", error.localizedDescription))
        }
    }

    /// Removes the worktrees of the project's settled threads. Worktrees with uncommitted changes stay.
    public func cleanupCodeProjectWorktrees(projectId: String) async {
        guard !isCleaningCodeWorktrees else { return }
        isCleaningCodeWorktrees = true
        defer { isCleaningCodeWorktrees = false }
        do {
            let res = try await codeTransport(local: isLocalCodeProject(projectId))
                .cleanupCodeProjectWorktrees(projectId: projectId)
            if let git = res.git { storeCodeGitStatus(git, projectId: projectId, threadId: nil) }
            await refreshCodeStateQuietly()
            if !res.cleaned.isEmpty && !res.skipped.isEmpty {
                showInfo("\(L("Cleaned %@ worktree(s)", res.cleaned.count)) · \(L("Kept %@ worktree(s) with changes", res.skipped.count))")
            } else if !res.cleaned.isEmpty {
                showInfo(L("Cleaned %@ worktree(s)", res.cleaned.count))
            } else if !res.skipped.isEmpty {
                showInfo(L("Kept %@ worktree(s) with changes", res.skipped.count))
            } else {
                showInfo(L("No settled worktrees to clean"))
            }
        } catch {
            showError(L("Couldn't remove worktree. %@", error.localizedDescription))
        }
    }

    public func refreshCodeDaemonHealth() async {
        if let localHealth = try? await codeTransport(local: true).fetchCodeDaemonHealth() {
            localBridgeHealth = localHealth
            if localHealth.executableStale == true, let baseURL = URL(string: "http://\(MacBridgeAgent.activeListenAddress)") {
                await runBundledBridgeSync(baseURL: baseURL)
            }
        }
    }

    public var isLocalBridgeOutdated: Bool {
        let ver = localBridgeHealth?.version ?? localCodeDaemonVersion
        guard let ver, !ver.isEmpty else { return false }
        return ver.compare(Self.minimumSupportedDaemonVersion, options: .numeric) == .orderedAscending
    }

    // MARK: - FTS5 Search & Background Notifications

    func syncCodeSearchAndApprovalRulesFromState() {
        let rules = localCodeState?.approvalRules ?? []
        if !rules.isEmpty {
            codeApprovalRules = rules
        }
    }

    public func runCodeFullTextSearch(query: String) {
        codeFullTextSearchTask?.cancel()
        codeFullTextSearchSeq &+= 1
        let seq = codeFullTextSearchSeq
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            codeSearchHits = []
            return
        }
        let store = self.store
        codeFullTextSearchTask = Task { [weak self] in
            let hits = await Task.detached(priority: .userInitiated) {
                (try? store.searchCode(query: trimmed, limit: 30)) ?? []
            }.value
            guard !Task.isCancelled,
                  let self,
                  self.codeFullTextSearchSeq == seq else {
                return
            }
            self.codeSearchHits = hits
        }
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
            if let side = codeThread(id: threadId), side.isSideChat {
                return NSApp.isActive && isCodeSideChatShown && selectedCodeThread?.id == side.parentThreadId
            }
            return NSApp.isActive && selectedCodeThread?.id == threadId
        }()
        guard !viewingThisThread else { return }
        codeOnNotificationEvent?(CodeNotificationEvent(kind: kind, threadId: threadId, title: title, subtitle: subtitle, body: body))
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
