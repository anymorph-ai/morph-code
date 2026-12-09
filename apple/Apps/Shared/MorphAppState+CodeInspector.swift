import Foundation
import Observation
import os
import MorphCore
#if os(macOS)
import AppKit
import SystemConfiguration
#else
import UIKit
#endif

extension MorphAppState {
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
                codeMessagesByThread[tid] = current
            }
        } catch {
            showError(L("Couldn't run command. %@", error.localizedDescription))
        }
    }

    public func decideCodeApproval(id: String, decision: String, threadId: String? = nil) async {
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
            _ = try await codeTransport(local: true).decideCodeApproval(id: id, decision: decision)
            Task { [weak self] in
                await self?.refreshCodeStateQuietly()
            }
            showInfo(decision == "denied" ? L("Execution denied.") : L("Execution approved."))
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

    /// Stores Git status keyed by `threadId` (for worktree isolation) alongside backward-compatible project fallback.
    func storeCodeGitStatus(_ status: CodeGitStatus, projectId: String, threadId: String?) {
        if let threadId, !threadId.isEmpty {
            codeGitStatusByThread[threadId] = status
        }
        codeGitStatusByProject[projectId] = status
    }

    /// Stores PR status keyed by `threadId` (for worktree isolation) alongside backward-compatible project fallback.
    func storeCodeGitPR(_ status: CodeGitPRStatusResponse, projectId: String, threadId: String?) {
        if let threadId, !threadId.isEmpty {
            codeGitPRByThread[threadId] = status
        }
        codeGitPRByProject[projectId] = status
    }

    public func codeGitStatus(projectId: String, threadId: String?) -> CodeGitStatus? {
        if let threadId, let byThread = codeGitStatusByThread[threadId] {
            return byThread
        }
        return codeGitStatusByProject[projectId]
    }

    public func codeGitPR(projectId: String, threadId: String?) -> CodeGitPRStatusResponse? {
        if let threadId, let byThread = codeGitPRByThread[threadId] {
            return byThread
        }
        return codeGitPRByProject[projectId]
    }

    public func refreshCodeGitStatus(projectId: String, threadId: String? = nil) async {
        codeGitLoadCount += 1
        isLoadingCodeGit = true
        defer {
            codeGitLoadCount = max(0, codeGitLoadCount - 1)
            isLoadingCodeGit = codeGitLoadCount > 0
        }
        do {
            let status = try await codeTransport(local: true)
                .fetchCodeGitStatus(projectId: projectId, threadId: threadId)
            storeCodeGitStatus(status, projectId: projectId, threadId: threadId)
        } catch {
            // Non-git folder or offline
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
        do {
            let status = try await codeTransport(local: isLocalCodeProject(projectId))
                .checkoutCodeBranch(projectId: projectId, threadId: threadId, branch: branch)
            storeCodeGitStatus(status, projectId: projectId, threadId: threadId)
            showInfo(L("Switched branch to %@.", branch))
        } catch {
            showError(L("Couldn't switch branch. %@", error.localizedDescription))
        }
    }

    public func revertCodeFile(projectId: String, threadId: String?, path: String) async {
        do {
            let status = try await codeTransport(local: isLocalCodeProject(projectId))
                .revertCodeFile(projectId: projectId, threadId: threadId, path: path)
            storeCodeGitStatus(status, projectId: projectId, threadId: threadId)
            showInfo(L("Reverted changes in %@.", path))
        } catch {
            showError(L("Couldn't revert file. %@", error.localizedDescription))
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
        threadId: String? = nil
    ) async -> Bool {
        let isLocal = threadId.map { isLocalCodeThread($0) } ?? (selectedCodeTarget == .local)
        do {
            let answered = try await codeTransport(local: isLocal).answerCodeQuestion(questionId: id, action: action, answers: answers)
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
            codeMessagesByThread[res.thread.id] = res.messages
            await refreshCodeState()
            await selectCodeThread(res.thread)
            showInfo(L("Forked conversation into a new thread."))
        } catch {
            showError(L("Couldn't fork conversation. %@", error.localizedDescription))
        }
    }

    func codeGitDiffKey(projectId: String, threadId: String?, path: String, staged: Bool) -> String {
        "\(projectId)|\(threadId ?? "")|\(staged ? "S" : "U")|\(path)"
    }

    public func cachedCodeGitFileDiff(projectId: String, threadId: String? = nil, path: String, staged: Bool) -> CodeGitFileDiff? {
        codeGitFileDiffs[codeGitDiffKey(projectId: projectId, threadId: threadId, path: path, staged: staged)]
    }

    public func fetchCodeGitFileDiff(projectId: String, threadId: String?, path: String, staged: Bool = false) async {
        do {
            let diff = try await codeTransport(local: isLocalCodeProject(projectId))
                .fetchCodeGitFileDiff(projectId: projectId, threadId: threadId, path: path, staged: staged)
            codeGitFileDiffs[codeGitDiffKey(projectId: projectId, threadId: threadId, path: path, staged: staged)] = diff
        } catch {
            // File may have been reverted or deleted.
        }
    }

    public func stageCodeGit(projectId: String, threadId: String?, path: String? = nil, all: Bool = false, hunkIndex: Int? = nil) async {
        do {
            let status = try await codeTransport(local: isLocalCodeProject(projectId))
                .stageCodeGit(projectId: projectId, threadId: threadId, path: path, all: all, hunkIndex: hunkIndex)
            storeCodeGitStatus(status, projectId: projectId, threadId: threadId)
            if let path {
                await fetchCodeGitFileDiff(projectId: projectId, threadId: threadId, path: path, staged: false)
                await fetchCodeGitFileDiff(projectId: projectId, threadId: threadId, path: path, staged: true)
            }
        } catch {
            showError(L("Couldn't stage changes. %@", error.localizedDescription))
        }
    }

    public func unstageCodeGit(projectId: String, threadId: String?, path: String? = nil, all: Bool = false, hunkIndex: Int? = nil) async {
        do {
            let status = try await codeTransport(local: isLocalCodeProject(projectId))
                .unstageCodeGit(projectId: projectId, threadId: threadId, path: path, all: all, hunkIndex: hunkIndex)
            storeCodeGitStatus(status, projectId: projectId, threadId: threadId)
            if let path {
                await fetchCodeGitFileDiff(projectId: projectId, threadId: threadId, path: path, staged: false)
                await fetchCodeGitFileDiff(projectId: projectId, threadId: threadId, path: path, staged: true)
            }
        } catch {
            showError(L("Couldn't unstage changes. %@", error.localizedDescription))
        }
    }

    public func discardCodeGitHunk(projectId: String, threadId: String?, path: String, hunkIndex: Int) async {
        do {
            let status = try await codeTransport(local: isLocalCodeProject(projectId))
                .discardCodeGitHunk(projectId: projectId, threadId: threadId, path: path, hunkIndex: hunkIndex)
            storeCodeGitStatus(status, projectId: projectId, threadId: threadId)
            await fetchCodeGitFileDiff(projectId: projectId, threadId: threadId, path: path, staged: false)
            showInfo(L("Reverted selected hunk."))
        } catch {
            showError(L("Couldn't revert hunk. %@", error.localizedDescription))
        }
    }

    public func commitCodeGit(projectId: String, threadId: String?, message: String) async -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        do {
            let res = try await codeTransport(local: isLocalCodeProject(projectId))
                .commitCodeGit(projectId: projectId, threadId: threadId, message: trimmed)
            storeCodeGitStatus(res.git, projectId: projectId, threadId: threadId)
            codeGitFileDiffs = codeGitFileDiffs.filter { !$0.key.hasPrefix("\(projectId)|") }
            let shortSHA = res.commit.map { " (\($0))" } ?? ""
            showInfo(L("Committed%@.", shortSHA))
            return true
        } catch {
            showError(L("Couldn't commit. %@", error.localizedDescription))
            return false
        }
    }

    /// The terminal a thread opens. A thread with its own worktree gets a shell in that worktree, and the project's
    /// other threads and its new-thread screen share the shell in the project folder.
    public func codeTerminalKey(projectId: String, threadId: String?) -> String {
        let worktree = threadId.flatMap { id in codeThreads.first { $0.id == id }?.worktreePath } ?? ""
        return worktree.isEmpty ? projectId : "\(projectId)|\(worktree)"
    }

    public func ensureCodeTerminalSession(projectId: String, threadId: String?) async {
        let key = codeTerminalKey(projectId: projectId, threadId: threadId)
        if let existing = codeTerminalSessions[key], existing.running {
            return
        }
        await restartCodeTerminalSession(projectId: projectId, threadId: threadId)
    }

    public func restartCodeTerminalSession(projectId: String, threadId: String?) async {
        let key = codeTerminalKey(projectId: projectId, threadId: threadId)
        await closeCodeTerminalSession(projectId: projectId, threadId: threadId)
        do {
            let transport = try await codeTransport(local: isLocalCodeProject(projectId))
            let session = try await transport.createCodeTerminalSession(projectId: projectId, threadId: threadId, cols: 100, rows: 28)
            let stream = transport.streamCodeTerminalSession(sessionId: session.id)
            codeTerminalSessions[key] = session
            codeTerminalScreens[key] = TerminalScreen(columns: session.cols, rows: session.rows)
            codeTerminalOutputs[key] = ""
            let sid = session.id
            let task = Task { [weak self] in
                for await ev in stream {
                    guard let self, !Task.isCancelled else { break }
                    if let raw = ev.data, !raw.isEmpty {
                        self.codeTerminalScreens[key]?.write(raw)
                        self.publishTerminalSnapshot(forKey: key)
                    }
                    if ev.type == "exit" {
                        if var s = self.codeTerminalSessions[key], s.id == sid {
                            s.running = false
                            s.exitCode = ev.exitCode
                            self.codeTerminalSessions[key] = s
                        }
                    }
                }
                // The stream ended without the shell's exit: the server closed the session or the connection dropped.
                // The session shows as stopped, so opening the terminal again starts a new one.
                guard let self, !Task.isCancelled, var s = self.codeTerminalSessions[key], s.id == sid, s.running else {
                    return
                }
                s.running = false
                self.codeTerminalSessions[key] = s
                self.codeTerminalOutputs[key, default: ""] += L("\nTerminal disconnected. Click ↻ to restart.\n")
            }
            codeTerminalStreamTasks[key] = task
        } catch {
            let message = L("Couldn't open terminal session. %@", error.localizedDescription)
            // The pane keeps the reason after the toast fades.
            codeTerminalOutputs[key] = message
            showError(message)
        }
    }

    public func sendCodeTerminalInput(projectId: String, threadId: String?, data: String) async {
        let key = codeTerminalKey(projectId: projectId, threadId: threadId)
        guard let session = codeTerminalSessions[key] else { return }
        do {
            try await codeTransport(local: isLocalCodeProject(projectId)).sendCodeTerminalInput(sessionId: session.id, data: data)
        } catch {
            showError(L("Couldn't send terminal input. %@", error.localizedDescription))
        }
    }

    public func clearCodeTerminalOutput(projectId: String, threadId: String?) {
        let key = codeTerminalKey(projectId: projectId, threadId: threadId)
        if let session = codeTerminalSessions[key] {
            codeTerminalScreens[key] = TerminalScreen(columns: session.cols, rows: session.rows)
        }
        codeTerminalOutputs[key] = ""
    }

    public func closeCodeTerminalSession(projectId: String, threadId: String?) async {
        let key = codeTerminalKey(projectId: projectId, threadId: threadId)
        codeTerminalStreamTasks.removeValue(forKey: key)?.cancel()
        codeTerminalScreens.removeValue(forKey: key)
        guard let session = codeTerminalSessions.removeValue(forKey: key) else { return }
        try? await codeTransport(local: isLocalCodeProject(projectId)).closeCodeTerminalSession(sessionId: session.id)
    }

    public func searchCodeFiles(projectId: String, threadId: String?, query: String) async {
        codeFileSearchTask?.cancel()
        let task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            do {
                let results = try await self.codeTransport(local: self.isLocalCodeProject(projectId))
                    .searchCodeFiles(projectId: projectId, threadId: threadId, query: query)
                guard !Task.isCancelled else { return }
                self.codeFileSearchResults = results
            } catch {
                if !Task.isCancelled {
                    self.codeFileSearchResults = []
                }
            }
        }
        codeFileSearchTask = task
        await task.value
    }

    /// Resolves a local macOS filesystem URL for a workspace, worktree, or absolute file path.
    /// Returns nil for remote API/HTTP URLs or paths that do not exist as regular files.
    public func resolveLocalCodeFileURL(source: String, projectId: String?, threadId: String?, isLocal: Bool) -> URL? {
        #if os(macOS)
        guard isLocal else { return nil }
        let thread = threadId.flatMap { id in codeThreads.first { $0.id == id } }
        let proj = projectId.flatMap { id in codeProjects.first { $0.id == id } }
        let candidates = MorphFileViewerSupport.localCandidatePaths(
            source: source,
            worktreePath: thread?.worktreePath,
            workspacePath: proj?.workspacePath
        )
        for path in candidates {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
        #else
        return nil
        #endif
    }

    /// Loads an image's or a file's bytes from this Mac's disk, the member's Mac bridge or the authenticated Morph
    /// server, with a size-bounded in-memory LRU cache.
    public func loadCodeFileData(source: String, projectId: String?, threadId: String?, isLocal: Bool) async -> Data? {
        let cacheKey = "\(isLocal ? "L" : "C")|\(projectId ?? "")|\(threadId ?? "")|\(source)"
        if let cached = codeFileCache[cacheKey] {
            return cached
        }
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let maxCachedEntryBytes = 8 * 1024 * 1024
        func cacheAndReturn(_ data: Data) -> Data {
            if data.count <= maxCachedEntryBytes {
                codeFileCache[cacheKey] = data
                codeFileCacheOrder.append(cacheKey)
                if codeFileCacheOrder.count > 64 {
                    let oldest = codeFileCacheOrder.removeFirst()
                    codeFileCache.removeValue(forKey: oldest)
                }
            }
            return data
        }

        #if os(macOS)
        if let localURL = resolveLocalCodeFileURL(source: trimmed, projectId: projectId, threadId: threadId, isLocal: isLocal),
           let data = try? Data(contentsOf: localURL) {
            return cacheAndReturn(data)
        }
        #endif

        let apiPath: String
        if trimmed.hasPrefix("/v1/code/") {
            apiPath = trimmed
        } else if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            apiPath = trimmed
        } else if let pid = projectId, !pid.isEmpty {
            var comps = URLComponents()
            comps.path = "/v1/code/files/raw"
            var items = [
                URLQueryItem(name: "projectId", value: pid),
                URLQueryItem(name: "path", value: trimmed),
            ]
            if let tid = threadId, !tid.isEmpty {
                items.append(URLQueryItem(name: "threadId", value: tid))
            }
            comps.queryItems = items
            apiPath = comps.string ?? trimmed
        } else {
            return nil
        }

        do {
            return cacheAndReturn(try await codeTransport(local: isLocal).fetchRawData(path: apiPath))
        } catch {
            return nil
        }
    }

}
