import Foundation
import Observation
import os
import MorphCore
#if os(macOS)
import AppKit
import SystemConfiguration
#endif

extension MorphAppState {
    // MARK: - Commands and Git
    public func runCodeTerminalCommand(projectId: String, command: String) async {
        let isLocal = isLocalCodeProject(projectId)
        do {
            let tid = selectedCodeThread?.id
            let res = try await codeTransport(local: isLocal).execCodeCommand(projectId: projectId, threadId: tid, command: command)
            if let tid {
                var current = codeMessagesByThread[tid] ?? []
                let msg = CodeMessage(
                    id: "cmsg-term-\(UUID().uuidString)",
                    threadId: tid,
                    role: "assistant",
                    content: "",
                    blocks: [res.block],
                    model: selectedCodeModel,
                    provider: nil,
                    routedAccount: nil,
                    executionTarget: isLocal ? .local : selectedCodeTarget,
                    createdAt: MorphPalette.isoString(from: Date())
                )
                current.append(msg)
                setCodeMessages(current, for: tid)
            }
        } catch {
            showError(L("Couldn't run command. %@", error.localizedDescription))
        }
    }

    public func decideCodeApproval(id: String, decision: String, threadId: String? = nil) async {
        let localApproval = true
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
                reason: nil,
                prefix: nil,
                scope: nil,
                targetAccessMode: nil,
                clearContext: nil
            )
            completePendingApprovalDecision(id: id, isLocal: localApproval, succeeded: true)
            applyApprovalDecisionResponse(res, isLocal: localApproval)
            Task { [weak self] in
                await self?.refreshCodeStateQuietly()
            }
            showInfo(decision == "denied" ? L("Denied execution request.") : L("Execution approved."))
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

    /// A decision can arrive on the stream before the next workspace or message fetch.
    func reconcileCodeApprovalDecision(_ approval: CodeApproval, isLocal: Bool) {
        guard approval.status != "pending" else { return }
        let tid = approval.threadId
        if let index = hydratedCodeApprovalsByThread[tid]?.firstIndex(where: { $0.id == approval.id }) {
            hydratedCodeApprovalsByThread[tid]?[index] = approval
        }
        guard codeApprovalsByThread[tid]?.contains(where: { $0.id == approval.id && $0.status == "pending" }) == true else { return }
        localCodeState = localCodeState?.removingApproval(approval.id)
    }

    func applyApprovalDecisionResponse(_ response: CodeApprovalDecisionResponse, isLocal: Bool) {
        reconcileCodeApprovalDecision(response.approval, isLocal: isLocal)
        guard let thread = response.thread else { return }
        applyThreadUpdateInMemory(thread, isLocal: isLocal)
        if thread.status == "running" {
            attachRunningCodeThreads()
        }
    }

    /// Primary-only operation responses must never populate a sibling's status.
    /// Diffs incoming `files` against the previous snapshot and invalidates `codeGitFileDiffs` only for changed paths.
    func storeCodeGitStatus(_ status: CodeGitStatus, projectId: String, threadId: String?) {
        let contextKey = codeGitContextKey(projectId: projectId, threadId: threadId, repoId: nil)
        codeGitStatusSeq[contextKey] = UUID()
        let previous: CodeGitStatus? = {
            if let threadId, !threadId.isEmpty {
                return codeGitStatusByThread[threadId]
            }
            return codeGitStatusByProject[projectId]
        }()
        invalidateChangedCodeGitFileDiffs(projectId: projectId, previous: previous, incoming: status)
        if let threadId, !threadId.isEmpty {
            codeGitStatusByThread[threadId] = status
            if let thread = codeThread(id: threadId),
               thread.projectId == projectId,
               thread.worktreePath?.isEmpty != false {
                codeGitStatusByProject[projectId] = status
            }
        } else {
            codeGitStatusByProject[projectId] = status
        }
        // A remembered New worktree is offered only once the folder is known to be a git repository (MR-0004).
        reapplyDefaultCodeNewThreadMode(projectId: projectId)
    }

    /// A refresh invalidates open logs even when a rerun reuses the same Actions run ID.
    func storeCodeGitPR(_ status: CodeGitPRStatusResponse, projectId: String, threadId: String?) {
        codeGitPRRevision[.init(projectId: projectId, threadId: threadId)] = UUID()
        if let threadId, !threadId.isEmpty {
            codeGitPRByThread[threadId] = status
        } else {
            codeGitPRByProject[projectId] = status
        }
    }

    public func codeGitStatus(projectId: String, threadId: String?) -> CodeGitStatus? {
        if let repoId = selectedCodeRepoId(for: projectId) {
            return codeGitStatusBySibling[codeGitContextKey(projectId: projectId, threadId: threadId, repoId: repoId)]
        }
        if let threadId {
            return codeGitStatusByThread[threadId]
        }
        return codeGitStatusByProject[projectId]
    }

    public func codeGitPR(projectId: String, threadId: String?) -> CodeGitPRStatusResponse? {
        if let threadId, !threadId.isEmpty { return codeGitPRByThread[threadId] }
        return codeGitPRByProject[projectId]
    }

    public func refreshCodeGitStatus(projectId: String, threadId: String? = nil) async {
        let isLocal = isLocalCodeProject(projectId)
        let repoId = selectedCodeRepoId(for: projectId)
        let key = codeGitContextKey(projectId: projectId, threadId: threadId, repoId: repoId)
        let seq = UUID()
        codeGitStatusSeq[key] = seq
        codeGitLoadCount += 1
        isLoadingCodeGit = true
        defer {
            codeGitLoadCount = max(0, codeGitLoadCount - 1)
            isLoadingCodeGit = codeGitLoadCount > 0
        }
        do {
            let status = try await codeTransport(local: isLocal)
                .fetchCodeGitStatus(projectId: projectId, threadId: threadId, repoId: repoId)
            guard !Task.isCancelled,
                  selectedCodeRepoId(for: projectId) == repoId,
                  codeGitStatusSeq[key] == seq else {
                return
            }
            if repoId != nil {
                let previous = codeGitStatusBySibling[key]
                codeGitStatusBySibling[key] = status
                invalidateChangedCodeGitFileDiffs(projectId: projectId, previous: previous, incoming: status)
            } else {
                storeCodeGitStatus(status, projectId: projectId, threadId: threadId)
            }
        } catch {
            guard !Task.isCancelled,
                  selectedCodeRepoId(for: projectId) == repoId, codeGitStatusSeq[key] == seq else { return }
            invalidateCodeGitFileDiffs(projectId: projectId)
        }
    }

    public func createCodeWorktreeThread(projectId: String, branch: String, baseBranch: String? = nil) async {
        let clean = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        do {
            let res = try await codeTransport(local: isLocalCodeProject(projectId)).createCodeWorktree(
                projectId: projectId,
                branch: clean,
                baseBranch: baseBranch,
                createThread: true,
                model: selectedCodeModel
            )
            await refreshCodeState()
            if let th = res.thread {
                await selectCodeThread(th)
            }
            await refreshCodeGitStatus(projectId: projectId, threadId: res.thread?.id)
            showInfo(L("Created thread on worktree branch %@.", res.branch))
        } catch {
            showError(L("Couldn't create worktree. %@", error.localizedDescription))
        }
    }

    public func checkoutCodeBranch(projectId: String, threadId: String?, branch: String) async {
        await mutateCodeWorkingTree(projectId: projectId, threadId: threadId, failure: L("Couldn't switch branch."), success: L("Switched branch to %@.", branch)) { transport in
            _ = try await transport.checkoutCodeBranch(projectId: projectId, threadId: threadId, branch: branch)
        }
    }

    public func revertCodeFile(projectId: String, threadId: String?, path: String) async {
        await mutateCodeWorkingTree(projectId: projectId, threadId: threadId, failure: L("Couldn't revert file."), success: L("Reverted changes in %@.", path)) { transport in
            _ = try await transport.revertCodeFile(projectId: projectId, threadId: threadId, path: path)
        }
    }

    public struct CodeModelIssue: Equatable {
        public let modelName: String
        public let reason: String
        public let fallback: CodeModelOption?
    }

    /// Returns a recovery hint when the model has 0 healthy accounts in the active pool.
    public func codeModelIssue(for modelId: String) -> CodeModelIssue? {
        let options = availableCodeModels
        guard let current = options.first(where: { $0.id == modelId }),
              current.available == false else {
            return nil
        }
        let reason = current.unavailableReason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = options.first { $0.id != "auto" && $0.id != "orchestrator" && $0.id != current.id && $0.available == true }
            ?? options.first { $0.id == "auto" && $0.available == true }
        return CodeModelIssue(
            modelName: CodeModelMenu.name(current),
            reason: (reason?.isEmpty == false ? reason! : L("No available accounts")),
            fallback: fallback
        )
    }

    /// Moves the composer to the next permission mode (bound to Shift+Tab).
    public func cycleCodeAccessMode() {
        selectedCodeAccessMode = selectedCodeAccessMode.next
        showInfo(L("Permission mode: %@", selectedCodeAccessMode.label))
    }

    @discardableResult
    public func answerCodeQuestion(
        id: String,
        action: String = "accept",
        answers: [String: [String]],
        threadId: String? = nil,
        attachments: [CodeQuestionAttachment] = []
    ) async -> Bool {
        let isLocal = threadId.map { isLocalCodeThread($0) } ?? (selectedCodeTarget == .local)
        do {
            let answered = try await codeTransport(local: isLocal).answerCodeQuestion(
                questionId: id,
                action: action,
                answers: answers,
                attachments: attachments.isEmpty ? nil : attachments
            )
            let resolvedEvent = CodeStreamEvent(
                type: "question_answered",
                threadId: threadId ?? answered.threadId,
                question: answered
            )
            if let tid = threadId ?? Optional(answered.threadId), let run = codeLiveRuns[tid], run.question?.id == id {
                run.apply(resolvedEvent)
            } else {
                for run in codeLiveRuns.values where run.question?.id == id {
                    run.apply(resolvedEvent)
                }
            }
            localCodeState = localCodeState?.removingQuestion(id)
            Task { [weak self] in
                await self?.refreshCodeStateQuietly()
            }
            return true
        } catch {
            showError(L("Couldn't send answer. %@", error.localizedDescription))
            return false
        }
    }

    public func forkCodeThread(threadId: String, messageId: String? = nil) async {
        do {
            let res = try await codeTransport(local: isLocalCodeThread(threadId))
                .forkCodeThread(threadId: threadId, messageId: messageId, title: nil)
            setCodeMessages(res.messages, for: res.thread.id)
            await refreshCodeState()
            await selectCodeThread(res.thread)
            if res.excludedRunningTurn == true {
                showInfo(L("Forked completed turns into a new thread. The running task stays in the original thread."))
            } else {
                showInfo(L("Forked into a new thread."))
            }
        } catch {
            showError(L("Couldn't fork thread. %@", error.localizedDescription))
        }
    }

    private func codeGitContextKey(projectId: String, threadId: String?, repoId: String?) -> String {
        "\(projectId)|\(threadId ?? "")|\(repoId ?? "primary")"
    }

    func codeGitDiffKey(projectId: String, threadId: String?, path: String, staged: Bool) -> String {
        let scope = codeGitContextKey(projectId: projectId, threadId: threadId, repoId: selectedCodeRepoId(for: projectId))
        return "\(scope)|\(staged ? "S" : "U")|\(path)"
    }

    func invalidateCodeGitFileDiffs(projectId: String) {
        let prefix = "\(projectId)|"
        codeGitDiffGeneration[projectId] = UUID()
        codeGitFileDiffs = codeGitFileDiffs.filter { !$0.key.hasPrefix(prefix) }
        codeGitFileDiffFailures = codeGitFileDiffFailures.filter { !$0.hasPrefix(prefix) }
        codeGitFileDiffRequests = codeGitFileDiffRequests.filter { !$0.key.hasPrefix(prefix) }
    }

    private func invalidateChangedCodeGitFileDiffs(
        projectId: String,
        previous: CodeGitStatus?,
        incoming: CodeGitStatus
    ) {
        guard let previous,
              previous.branch == incoming.branch,
              previous.isRepo == incoming.isRepo else {
            invalidateCodeGitFileDiffs(projectId: projectId)
            return
        }
        var prevByPath: [String: CodeGitFileChange] = [:]
        prevByPath.reserveCapacity(previous.files.count)
        for file in previous.files {
            prevByPath[file.path] = file
        }
        var changedPaths = Set<String>()
        var nextPaths = Set<String>(minimumCapacity: incoming.files.count)
        for file in incoming.files {
            nextPaths.insert(file.path)
            if prevByPath[file.path] != file {
                changedPaths.insert(file.path)
            }
        }
        for path in prevByPath.keys where !nextPaths.contains(path) {
            changedPaths.insert(path)
        }
        guard !changedPaths.isEmpty else { return }
        let prefix = "\(projectId)|"
        let matchesChanged: (String) -> Bool = { key in
            guard key.hasPrefix(prefix) else { return false }
            let parts = key.split(separator: "|", maxSplits: 4, omittingEmptySubsequences: false)
            guard parts.count >= 5 else { return true }
            return changedPaths.contains(String(parts[4]))
        }
        var removedAny = false
        for key in Array(codeGitFileDiffs.keys) where matchesChanged(key) {
            codeGitFileDiffs.removeValue(forKey: key)
            removedAny = true
        }
        for key in Array(codeGitFileDiffFailures) where matchesChanged(key) {
            codeGitFileDiffFailures.remove(key)
            removedAny = true
        }
        for key in Array(codeGitFileDiffRequests.keys) where matchesChanged(key) {
            codeGitFileDiffRequests.removeValue(forKey: key)
            removedAny = true
        }
        if removedAny {
            codeGitDiffGeneration[projectId] = UUID()
        }
    }

    func fetchCodeGitFileDiff(projectId: String, threadId: String?, path: String, staged: Bool, key: String, generation: UUID?) async {
        let repoId = selectedCodeRepoId(for: projectId)
        let isLocal = isLocalCodeProject(projectId)
        let request = UUID()
        guard !Task.isCancelled, codeGitDiffGeneration[projectId] == generation,
              key == codeGitDiffKey(projectId: projectId, threadId: threadId, path: path, staged: staged),
              codeGitPendingMutations[projectId] == nil else { return }
        codeGitFileDiffRequests[key] = request
        defer {
            if codeGitFileDiffRequests[key] == request { codeGitFileDiffRequests.removeValue(forKey: key) }
        }
        func isCurrent() -> Bool {
            !Task.isCancelled
                && selectedCodeRepoId(for: projectId) == repoId && codeGitDiffGeneration[projectId] == generation
                && codeGitFileDiffRequests[key] == request
        }
        do {
            let diff = try await codeTransport(local: isLocal)
                .fetchCodeGitFileDiff(projectId: projectId, threadId: threadId, path: path, staged: staged, repoId: repoId)
            guard isCurrent() else { return }
            codeGitFileDiffs[key] = diff
            codeGitFileDiffFailures.remove(key)
        } catch {
            guard isCurrent() else { return }
            codeGitFileDiffs.removeValue(forKey: key)
            codeGitFileDiffFailures.insert(key)
        }
    }

    private func mutateCodeWorkingTree(
        projectId: String, threadId: String?, failure: String, success: String? = nil,
        operation: (any MorphTransport) async throws -> Void
    ) async {
        guard selectedCodeRepoId(for: projectId) == nil, codeGitPendingMutations[projectId] == nil else { return }
        let isLocal = isLocalCodeProject(projectId)
        let mutation = UUID()
        codeGitPendingMutations[projectId] = mutation
        invalidateCodeGitFileDiffs(projectId: projectId)
        defer {
            if codeGitPendingMutations[projectId] == mutation {
                codeGitPendingMutations.removeValue(forKey: projectId)
                invalidateCodeGitFileDiffs(projectId: projectId)
            }
        }
        do {
            let transport = try await codeTransport(local: isLocal)
            guard !Task.isCancelled,
                  selectedCodeRepoId(for: projectId) == nil, codeGitPendingMutations[projectId] == mutation else { return }
            try await operation(transport)
            if let success { showInfo(success) }
        } catch {
            showError("\(failure) \(error.localizedDescription)")
        }
        guard codeGitPendingMutations[projectId] == mutation else { return }
        // Don't publish a mutation response: its snapshot may precede a refresh, and the selection may have changed.
        await refreshCodeGitStatus(projectId: projectId, threadId: threadId)
    }

    public func stageCodeGit(projectId: String, threadId: String?, path: String? = nil, all: Bool = false, hunkIndex: Int? = nil, hunkProof: String? = nil) async {
        await mutateCodeWorkingTree(projectId: projectId, threadId: threadId, failure: L("Couldn't stage changes.")) { transport in
            _ = try await transport.stageCodeGit(projectId: projectId, threadId: threadId, path: path, all: all, hunkIndex: hunkIndex, hunkProof: hunkProof)
        }
    }

    public func unstageCodeGit(projectId: String, threadId: String?, path: String? = nil, all: Bool = false, hunkIndex: Int? = nil, hunkProof: String? = nil) async {
        await mutateCodeWorkingTree(projectId: projectId, threadId: threadId, failure: L("Couldn't unstage changes.")) { transport in
            _ = try await transport.unstageCodeGit(projectId: projectId, threadId: threadId, path: path, all: all, hunkIndex: hunkIndex, hunkProof: hunkProof)
        }
    }

    public func discardCodeGitHunk(projectId: String, threadId: String?, path: String, hunkIndex: Int, hunkProof: String) async {
        await mutateCodeWorkingTree(projectId: projectId, threadId: threadId, failure: L("Couldn't revert hunk."), success: L("Reverted selected hunk.")) { transport in
            _ = try await transport.discardCodeGitHunk(projectId: projectId, threadId: threadId, path: path, hunkIndex: hunkIndex, hunkProof: hunkProof)
        }
    }

    public func commitCodeGit(projectId: String, threadId: String?, message: String) async -> Bool {
        await commitCodeGitWithOptions(projectId: projectId, threadId: threadId, message: message, amend: false)
    }

    /// The folder a thread's terminals run in, as a key: the thread's own worktree, or the project folder its other
    /// threads and its new-thread screen share. Each terminal tab adds its id to it (`codeTerminalSessionKey`).
    public func codeTerminalKey(projectId: String, threadId: String?) -> String {
        let worktree = threadId.flatMap { codeThread(id: $0)?.worktreePath } ?? ""
        return worktree.isEmpty ? projectId : "\(projectId)|\(worktree)"
    }

    public func searchCodeFiles(projectId: String, threadId: String?, query: String) async {
        codeFileSearchTask?.cancel()
        codeFileSearchSeq &+= 1
        let seq = codeFileSearchSeq
        let isLocal = isLocalCodeProject(projectId)
        let task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self,
                  self.codeFileSearchSeq == seq else { return }
            do {
                let results = try await self.codeTransport(local: isLocal)
                    .searchCodeFiles(projectId: projectId, threadId: threadId, query: query)
                guard !Task.isCancelled,
                      self.codeFileSearchSeq == seq else { return }
                self.codeFileSearchResults = results
            } catch {
                if !Task.isCancelled,
                   self.codeFileSearchSeq == seq {
                    self.codeFileSearchResults = []
                }
            }
        }
        codeFileSearchTask = task
        await task.value
    }

    /// Debounced, cancellable `#PR` picker search with per-project sequence token guarding against out-of-order responses.
    public func refreshCodeGitPRsDebounced(projectId: String, query: String? = nil, threadId: String? = nil) async {
        codeGitPRsSearchTask?.cancel()
        codeGitPRsSearchSeq[projectId, default: 0] &+= 1
        let seq = codeGitPRsSearchSeq[projectId]!
        let isLocal = isLocalCodeProject(projectId)
        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines)
        let task = Task { [weak self] in
            if let trimmed, !trimmed.isEmpty {
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard !Task.isCancelled, let self,
                  self.codeGitPRsSearchSeq[projectId] == seq else { return }
            do {
                let response = try await self.codeTransport(local: isLocal).fetchCodeGitPRs(
                    projectId: projectId,
                    query: trimmed?.isEmpty == false ? trimmed : nil,
                    threadId: threadId,
                    limit: 20
                )
                guard !Task.isCancelled,
                      self.codeGitPRsSearchSeq[projectId] == seq else { return }
                let nextPRs = response.available ? response.prs : []
                if self.codeGitPRsByProject[projectId] != nextPRs {
                    self.codeGitPRsByProject[projectId] = nextPRs
                }
            } catch {
                // Keep previously loaded PRs on transient failure.
            }
        }
        codeGitPRsSearchTask = task
        await task.value
    }

    /// Computes candidate local filesystem paths on `@MainActor` without performing any disk I/O.
    func localCodeFileCandidatePaths(source: String, projectId: String?, threadId: String?, isLocal: Bool) -> [String] {
        #if os(macOS)
        guard isLocal else { return [] }
        let thread = threadId.flatMap { codeThread(id: $0) }
        let proj = codeCatalogIndex.project(id: projectId)
        return MorphFileViewerSupport.localCandidatePaths(
            source: source,
            worktreePath: thread?.worktreePath,
            workspacePath: proj?.workspacePath
        )
        #else
        return []
        #endif
    }

    /// Resolves a local macOS filesystem URL for a workspace, worktree, or absolute file path.
    /// Returns nil for remote API/HTTP URLs, cloud projects, folders, or paths that do not exist as regular files.
    public func resolveLocalCodeFileURL(source: String, projectId: String?, threadId: String?, isLocal: Bool) -> URL? {
        resolveLocalCodeURL(
            source: source,
            projectId: projectId,
            threadId: threadId,
            isLocal: isLocal,
            isDirectory: false
        )
    }

    /// Resolves a local macOS folder URL for a workspace, worktree, or absolute folder path.
    /// Returns nil for remote API/HTTP URLs, cloud projects, files, or paths that are not folders.
    public func resolveLocalCodeDirectoryURL(source: String, projectId: String?, threadId: String?, isLocal: Bool) -> URL? {
        resolveLocalCodeURL(
            source: source,
            projectId: projectId,
            threadId: threadId,
            isLocal: isLocal,
            isDirectory: true
        )
    }

    private func resolveLocalCodeURL(
        source: String,
        projectId: String?,
        threadId: String?,
        isLocal: Bool,
        isDirectory: Bool
    ) -> URL? {
        #if os(macOS)
        let candidates = localCodeFileCandidatePaths(
            source: source,
            projectId: projectId,
            threadId: threadId,
            isLocal: isLocal
        )
        guard let existing = MorphFileViewerSupport.existingLocalPath(
            among: candidates,
            matchingDirectory: isDirectory
        ) else {
            return nil
        }
        return URL(fileURLWithPath: existing.path)
        #else
        return nil
        #endif
    }

    /// Resolves a local macOS filesystem URL off `@MainActor` so `FileManager.fileExists` never blocks UI rendering.
    public func resolveLocalCodeFileURLAsync(source: String, projectId: String?, threadId: String?, isLocal: Bool) async -> URL? {
        #if os(macOS)
        let candidates = localCodeFileCandidatePaths(source: source, projectId: projectId, threadId: threadId, isLocal: isLocal)
        guard !candidates.isEmpty else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> URL? in
            guard let existing = MorphFileViewerSupport.existingLocalPath(among: candidates, matchingDirectory: false) else {
                return nil
            }
            return URL(fileURLWithPath: existing.path)
        }.value
        #else
        return nil
        #endif
    }

    /// Clears the in-memory Morph Code file/image byte cache (e.g. on org/account switch or iOS memory warning).
    public func clearCodeFileCache() {
        codeFileCache.removeAll()
        codeFileCacheOrder.removeAll()
        codeFileCacheBytes = 0
        for task in inFlightCodeFileLoads.values {
            task.cancel()
        }
        inFlightCodeFileLoads.removeAll()
    }

    /// Clears only local/remote Mac entries from the in-memory file cache when switching target Macs.
    func clearLocalCodeFileCache() {
        let localKeys = codeFileCache.keys.filter {
            $0.split(separator: "|", maxSplits: 4, omittingEmptySubsequences: false).dropFirst(3).first == "L"
        }
        guard !localKeys.isEmpty else { return }
        let keySet = Set(localKeys)
        for key in localKeys {
            if let removed = codeFileCache.removeValue(forKey: key) {
                codeFileCacheBytes = max(0, codeFileCacheBytes - removed.count)
            }
        }
        codeFileCacheOrder.removeAll { keySet.contains($0) }
    }

    /// Builds a normalized disk-cache key for immutable content-hashed media so identical images share one entry
    /// across threads, projects, and Mac switches.
    private func normalizedImmutableCodeMediaDiskKey(trimmedSource: String, variantTag: String) -> String {
        if MorphFileViewerSupport.isImmutableGitHubCommitURL(trimmedSource) {
            return "gh|\(variantTag)|\(trimmedSource)"
        }
        return "art|\(serverURLString)|local|\(variantTag)|\(trimmedSource)"
    }

    /// Loads an image's or a file's bytes from this Mac's disk, the bounded on-disk cache (for immutable
    /// content-hashed artifacts and commit-SHA GitHub media), or the local morphcode daemon.
    public func loadCodeFileData(
        source: String,
        projectId: String?,
        threadId: String?,
        isLocal: Bool,
        preferPreview: Bool = true
    ) async -> Data? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let canCache = !MorphFileViewerSupport.requiresFreshData(trimmed)
        let diskCacheable = MorphFileViewerSupport.isImmutableCodeMediaSource(trimmed)
        let variantTag = preferPreview ? "P" : "F"
        let cacheKey: String
        let diskKey: String
        if diskCacheable {
            diskKey = normalizedImmutableCodeMediaDiskKey(trimmedSource: trimmed, variantTag: variantTag)
            cacheKey = diskKey
        } else {
            let rawKey = "L|\(variantTag)|\(projectId ?? "")|\(threadId ?? "")|\(trimmed)"
            cacheKey = "\(serverURLString)|local|\(rawKey)"
            diskKey = cacheKey
        }
        if canCache, let cached = codeFileCache[cacheKey] {
            codeFileCacheOrder.removeAll { $0 == cacheKey }
            codeFileCacheOrder.append(cacheKey)
            return cached
        }
        if canCache, let existing = inFlightCodeFileLoads[cacheKey] {
            return await existing.value
        }

        let localCandidates = localCodeFileCandidatePaths(
            source: trimmed,
            projectId: projectId,
            threadId: threadId,
            isLocal: isLocal
        )

        let loadTask = Task<Data?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            let maxCachedEntryBytes = 8 * 1024 * 1024
            let maxCachedEntries = 64
            let maxTotalCacheBytes = 128 * 1024 * 1024

            @MainActor
            func cacheAndReturn(_ data: Data, writeDisk: Bool = true) -> Data {
                guard canCache else {
                    return data
                }
                if data.count <= maxCachedEntryBytes {
                    if let existing = self.codeFileCache.updateValue(data, forKey: cacheKey) {
                        self.codeFileCacheBytes = max(0, self.codeFileCacheBytes - existing.count)
                    }
                    self.codeFileCacheBytes += data.count
                    self.codeFileCacheOrder.removeAll { $0 == cacheKey }
                    self.codeFileCacheOrder.append(cacheKey)
                    while (self.codeFileCacheOrder.count > maxCachedEntries || self.codeFileCacheBytes > maxTotalCacheBytes),
                          !self.codeFileCacheOrder.isEmpty {
                        let oldest = self.codeFileCacheOrder.removeFirst()
                        if let removed = self.codeFileCache.removeValue(forKey: oldest) {
                            self.codeFileCacheBytes = max(0, self.codeFileCacheBytes - removed.count)
                        }
                    }
                }
                if writeDisk && diskCacheable {
                    CodeImageDiskCache.shared.writeAsync(data, forKey: diskKey)
                }
                return data
            }

            if diskCacheable {
                let diskHit = await Task.detached(priority: .userInitiated) {
                    CodeImageDiskCache.shared.read(forKey: diskKey)
                }.value
                if let diskHit {
                    return cacheAndReturn(diskHit, writeDisk: false)
                }
            }

            #if os(macOS)
            if !localCandidates.isEmpty {
                let localData: Data? = await Task.detached(priority: .userInitiated) {
                    for path in localCandidates {
                        var isDir: ObjCBool = false
                        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue {
                            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                                return data
                            }
                        }
                    }
                    return nil
                }.value
                if let localData {
                    return cacheAndReturn(localData)
                }
            }
            #endif

            // Private GitHub blob/raw URLs fail with 404 over unauthenticated HTTPS; try resolving them
            // through the member's Morph Code server (local git repo lookup + thumbnail optimization) first.
            if MorphFileViewerSupport.isGitHubRepoFileURL(trimmed), let pid = projectId, !pid.isEmpty {
                let ghProxyPath = MorphFileViewerSupport.rawFileRequestPath(
                    source: trimmed,
                    projectId: pid,
                    threadId: threadId,
                    previewMaxWidth: (preferPreview && MorphFileViewerSupport.isRasterImagePath(trimmed)) ? 1600 : nil
                )
                if let data = try? await self.codeTransport(local: isLocal).fetchRawData(path: ghProxyPath), !data.isEmpty {
                    return cacheAndReturn(data)
                }
            }

            let apiPath: String
            if trimmed.hasPrefix("/v1/") {
                apiPath = preferPreview
                    ? MorphFileViewerSupport.previewAPIPath(for: trimmed)
                    : MorphFileViewerSupport.originalMediaSource(for: trimmed)
            } else if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
                apiPath = trimmed
            } else if let pid = projectId, !pid.isEmpty {
                apiPath = MorphFileViewerSupport.rawFileRequestPath(
                    source: trimmed,
                    projectId: pid,
                    threadId: threadId,
                    previewMaxWidth: (preferPreview && MorphFileViewerSupport.isRasterImagePath(trimmed)) ? 1600 : nil
                )
            } else {
                return nil
            }

            do {
                return cacheAndReturn(try await self.codeTransport(local: isLocal).fetchRawData(path: apiPath))
            } catch {
                return nil
            }
        }

        if canCache {
            inFlightCodeFileLoads[cacheKey] = loadTask
        }
        let result = await loadTask.value
        if canCache, inFlightCodeFileLoads[cacheKey] == loadTask {
            inFlightCodeFileLoads.removeValue(forKey: cacheKey)
        }
        return result
    }

}
