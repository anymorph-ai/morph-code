import Foundation
import MorphCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

public struct CodePreviewConsoleEntry: Identifiable, Sendable, Equatable {
    public enum Level: String, Sendable, Equatable {
        case error
        case warning
        case network
        case log
    }

    public let id: String
    public let level: Level
    public let message: String
    public let detail: String?
    public let timestamp: Date

    public init(
        id: String = UUID().uuidString,
        level: Level,
        message: String,
        detail: String? = nil,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.level = level
        self.message = message
        self.detail = detail
        self.timestamp = timestamp
    }
}

extension MorphAppState {
    // MARK: - Prompt History

    public func recordCodePromptHistory(_ rawPrompt: String) {
        let trimmed = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var next = codePromptHistory.filter { $0 != trimmed }
        next.insert(trimmed, at: 0)
        if next.count > 100 {
            next = Array(next.prefix(100))
        }
        codePromptHistory = next
    }

    // MARK: - Independent Thread Composer / Multi-Window Helpers

    public func insertCodeTextIntoComposer(_ snippet: String, threadId: String? = nil) {
        let trimmed = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let tid = threadId, tid != selectedCodeThreadId {
            let key = "thread:\(tid)"
            var draft = codeDraftsByKey[key] ?? CodeComposerDraft()
            if draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                draft.text = trimmed
            } else {
                draft.text += "\n\n" + trimmed
            }
            codeDraftsByKey[key] = draft
            codeDraftRevisionByThread[tid, default: 0] += 1
            return
        }
        if codeComposerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            codeComposerText = trimmed
        } else {
            codeComposerText += "\n\n" + trimmed
        }
        if let active = selectedCodeThreadId {
            codeDraftRevisionByThread[active, default: 0] += 1
        }
    }

    public func sendPreviewContextToComposer(
        text: String,
        imageData: Data? = nil,
        imageName: String? = nil,
        threadId: String? = nil
    ) {
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            insertCodeTextIntoComposer(text, threadId: threadId)
        }
        if let data = imageData, !data.isEmpty {
            let picked = MorphPickedImage.data(data, name: imageName ?? "preview-snapshot.png")
            if let tid = threadId, tid != selectedCodeThreadId {
                Task {
                    let result = await Task.detached(priority: .userInitiated) { Self.readCodeImage(picked) }.value
                    if case .success(let att) = result {
                        let key = "thread:\(tid)"
                        var draft = codeDraftsByKey[key] ?? CodeComposerDraft()
                        draft.attachments.append(att)
                        codeDraftsByKey[key] = draft
                        codeDraftRevisionByThread[tid, default: 0] += 1
                    }
                }
            } else {
                attachCodeImages([picked])
            }
        }
        showInfo(L("Added Preview details to composer."))
    }

    /// Sends or steers a prompt directly to a specific thread (used by independent secondary windows
    /// and programmatic plan-implementation triggers without changing `selectedCodeThreadId`).
    /// Optimistic submission state for a bound thread window, committed synchronously on frame 0.
    enum CodePreparedBoundSubmission {
        case followUp(thread: CodeThread, mode: CodeFollowUpMode, prompt: String, attachments: [CodeImageAttachment])
        case turn(
            thread: CodeThread,
            run: CodeLiveRun,
            prompt: String,
            attachments: [CodeImageAttachment],
            model: String,
            accessMode: CodeAccessMode,
            effort: CodeReasoningEffort
        )
    }

    func beginCodePromptForThread(
        threadId: String,
        rawPrompt: String,
        attachments: [CodeImageAttachment] = [],
        model: String? = nil,
        effort: CodeReasoningEffort? = nil,
        accessMode: CodeAccessMode? = nil,
        followUpMode: CodeFollowUpMode? = nil
    ) -> CodePreparedBoundSubmission? {
        let trimmed = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return nil }
        guard let thread = codeThreads.first(where: { $0.id == threadId }) else {
            showError(L("Thread not found."))
            return nil
        }
        let prompt = trimmed.isEmpty ? L("Please analyze the attached image.") : trimmed
        if !trimmed.isEmpty {
            recordCodePromptHistory(trimmed)
        }
        if codeLiveRuns[threadId] != nil {
            return .followUp(
                thread: thread,
                mode: followUpMode ?? codeFollowUpMode,
                prompt: prompt,
                attachments: attachments
            )
        }
        clearOptimisticCodeThreadTriageState(threadId: threadId)
        let requestedModel = model ?? thread.model
        let requestedAccess = accessMode ?? thread.accessMode ?? selectedCodeAccessMode
        let requestedEffort = effort ?? thread.reasoningEffort ?? selectedCodeEffort
        let run = CodeLiveRun(
            threadId: threadId,
            pendingPrompt: prompt,
            pendingImages: attachments,
            pendingModel: requestedModel,
            pendingEffort: requestedEffort
        )
        codeLiveRuns[threadId] = run
        return .turn(
            thread: thread,
            run: run,
            prompt: prompt,
            attachments: attachments,
            model: requestedModel,
            accessMode: requestedAccess,
            effort: requestedEffort
        )
    }

    @discardableResult
    func finishCodePromptForThread(_ submission: CodePreparedBoundSubmission) async -> Bool {
        switch submission {
        case .followUp(let thread, let mode, let prompt, let attachments):
            await sendCodeFollowUp(to: thread, mode: mode, prompt: prompt, attachments: attachments)
            return true
        case .turn(let thread, let run, let prompt, let attachments, let requestedModel, let requestedAccess, let requestedEffort):
            let threadId = thread.id
            let isLocal = isLocalCodeThread(threadId)
            do {
                let transport = try await codeTransport(local: isLocal)
                let images = try await uploadCodeImages(attachments, for: thread, transport: transport)
                let res = try await transport.sendCodeMessage(
                    threadId: threadId,
                    prompt: prompt,
                    images: images.isEmpty ? nil : images,
                    model: requestedModel,
                    executionTarget: codeTarget(of: thread),
                    accessMode: requestedAccess,
                    reasoningEffort: requestedEffort
                )
                run.submittedMessageId = res.userMessage.id
                appendCodeMessages([res.userMessage] + [res.reply].compactMap { $0 }, threadId: threadId)
                applyThreadUpdateInMemory(res.thread, isLocal: isLocal)
                if res.reply == nil {
                    followCodeThread(threadId)
                    let remaining = max(0, 0.38 - Date().timeIntervalSince(run.launchedAt))
                    if remaining > 0.01 {
                        Task { [weak self, weak run] in
                            try? await Task.sleep(for: .seconds(remaining))
                            guard let self, let run, self.codeLiveRuns[threadId] === run else { return }
                            run.pendingPrompt = nil
                        }
                    } else {
                        run.pendingPrompt = nil
                    }
                    if run.isCancelling {
                        run.isCancelling = false
                        await cancelCodeTurn(threadId: threadId)
                    }
                } else {
                    run.pendingPrompt = nil
                    endCodeRun(threadId)
                }
                return true
            } catch {
                endCodeRun(threadId)
                showError(L("Couldn't send message. %@", error.localizedDescription))
                return false
            }
        }
    }

    @discardableResult
    public func sendCodePromptForThread(
        threadId: String,
        rawPrompt: String,
        attachments: [CodeImageAttachment] = [],
        model: String? = nil,
        effort: CodeReasoningEffort? = nil,
        accessMode: CodeAccessMode? = nil,
        followUpMode: CodeFollowUpMode? = nil
    ) async -> Bool {
        guard let submission = beginCodePromptForThread(
            threadId: threadId,
            rawPrompt: rawPrompt,
            attachments: attachments,
            model: model,
            effort: effort,
            accessMode: accessMode,
            followUpMode: followUpMode
        ) else {
            return false
        }
        return await finishCodePromptForThread(submission)
    }

    // MARK: - Interactive Plan Approval & Plan -> Implement Transition

    public func decideCodePlanApproval(
        id: String,
        threadId: String,
        approve: Bool,
        targetAccessMode: CodeAccessMode = .defaultPermissions,
        clearContext: Bool = false,
        revisionReason: String = ""
    ) async {
        let localApproval = (localCodeState?.approvals.contains(where: { $0.id == id }) ?? false)
            || isLocalCodeThread(threadId)
        let decision = approve ? "allow_once" : "denied"
        let trimmedReason = revisionReason.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            _ = try await codeTransport(local: localApproval).decideCodeApproval(
                id: id,
                decision: decision,
                reason: approve ? nil : (trimmedReason.isEmpty ? L("Please revise the plan.") : trimmedReason),
                prefix: nil,
                scope: nil,
                targetAccessMode: approve ? targetAccessMode : nil,
                clearContext: approve ? clearContext : nil
            )
            if approve, selectedCodeThreadId == threadId {
                selectedCodeAccessMode = targetAccessMode
            }
            Task { [weak self] in
                await self?.refreshCodeStateQuietly()
            }
            if approve {
                showInfo(clearContext ? L("Plan approved. Starting implementation in a fresh context.") : L("Plan approved. Switched to implementation."))
            } else {
                showInfo(L("Requested plan revisions."))
            }
        } catch {
            showError(L("Couldn't process plan approval. %@", error.localizedDescription))
        }
    }

    /// Transitions a thread that completed a turn in `plan` mode
    /// into implementation mode, optionally starting from a fresh context via compact + implement turn.
    public func startImplementingPlanMessage(
        thread: CodeThread,
        planMarkdown: String,
        targetAccessMode: CodeAccessMode = .defaultPermissions,
        clearContext: Bool = false
    ) async {
        let isLocal = isLocalCodeThread(thread.id)
        if selectedCodeThreadId == thread.id {
            selectedCodeAccessMode = targetAccessMode
        }
        if clearContext {
            _ = try? await codeTransport(local: isLocal).compactCodeThread(threadId: thread.id)
        }
        let cleanPlan = planMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt: String
        if cleanPlan.isEmpty {
            prompt = L("Proceed with implementing the agreed plan.")
        } else {
            let truncated = cleanPlan.count > 12_000 ? String(cleanPlan.prefix(12_000)) + "\n…" : cleanPlan
            prompt = L("Implement the approved plan below:\n\n%@", truncated)
        }
        _ = await sendCodePromptForThread(
            threadId: thread.id,
            rawPrompt: prompt,
            model: thread.model,
            effort: thread.reasoningEffort,
            accessMode: targetAccessMode
        )
    }

    // MARK: - PR Details, Failing CI Logs, Commit History & AI Code Review

    public func refreshCodeGitPRDetails(projectId: String, threadId: String? = nil, number: Int? = nil) async {
        isLoadingCodePRDetails = true
        defer { isLoadingCodePRDetails = false }
        do {
            let details = try await codeTransport(local: isLocalCodeProject(projectId))
                .fetchCodeGitPRDetails(projectId: projectId, threadId: threadId, number: number)
            codeGitPRDetailsByProject[projectId] = details
        } catch {
            // Optional PR details when gh is offline or no PR exists
        }
    }

    public func fetchCodeGitPRCILogs(
        projectId: String,
        threadId: String? = nil,
        number: Int? = nil,
        check: String? = nil
    ) async -> CodeGitCILogResponse? {
        isLoadingCodeCILogs = true
        defer { isLoadingCodeCILogs = false }
        let cacheKey = "\(projectId)|\(number ?? 0)|\(check ?? "")"
        do {
            let res = try await codeTransport(local: isLocalCodeProject(projectId))
                .fetchCodeGitPRCILogs(projectId: projectId, threadId: threadId, number: number, check: check, tailLines: 250)
            codeGitCILogsByKey[cacheKey] = res
            return res
        } catch {
            showError(L("Couldn't load CI logs. %@", error.localizedDescription))
            return nil
        }
    }

    @discardableResult
    public func replyCodeGitPR(
        projectId: String,
        threadId: String? = nil,
        number: Int? = nil,
        reviewThreadId: String? = nil,
        body: String,
        resolve: Bool = false
    ) async -> Bool {
        do {
            _ = try await codeTransport(local: isLocalCodeProject(projectId))
                .replyCodeGitPR(
                    projectId: projectId,
                    threadId: threadId,
                    number: number,
                    reviewThreadId: reviewThreadId,
                    body: body,
                    resolve: resolve
                )
            await refreshCodeGitPRDetails(projectId: projectId, threadId: threadId, number: number)
            showInfo(resolve ? L("Resolved PR review thread.") : L("Posted PR reply."))
            return true
        } catch {
            showError(L("Couldn't send PR reply. %@", error.localizedDescription))
            return false
        }
    }

    public func refreshCodeGitLog(projectId: String, threadId: String? = nil, limit: Int = 40) async {
        isLoadingCodeCommitLog = true
        defer { isLoadingCodeCommitLog = false }
        do {
            let commits = try await codeTransport(local: isLocalCodeProject(projectId))
                .fetchCodeGitLog(projectId: projectId, threadId: threadId, limit: limit)
            codeGitCommitLogByProject[projectId] = commits
        } catch {
            // Ignore when folder is not a git repo
        }
    }

    public func loadCodeGitCommitDiff(projectId: String, threadId: String? = nil, sha: String) async -> CodeGitCommitDiff? {
        let key = "\(projectId)|\(sha)"
        if let cached = codeGitCommitDiffByKey[key] {
            return cached
        }
        do {
            let diff = try await codeTransport(local: isLocalCodeProject(projectId))
                .fetchCodeGitCommitDiff(projectId: projectId, threadId: threadId, sha: sha)
            codeGitCommitDiffByKey[key] = diff
            return diff
        } catch {
            showError(L("Couldn't load commit diff. %@", error.localizedDescription))
            return nil
        }
    }

    public func runCodeGitReview(
        projectId: String,
        threadId: String? = nil,
        scope: String = "working",
        baseBranch: String? = nil
    ) async -> CodeReviewResponse? {
        isRunningCodeReview = true
        defer { isRunningCodeReview = false }
        do {
            let result = try await codeTransport(local: isLocalCodeProject(projectId))
                .runCodeGitReview(projectId: projectId, threadId: threadId, scope: scope, baseBranch: baseBranch)
            codeReviewResultByProject[projectId] = result
            if result.findings.isEmpty {
                showInfo(L("Code review complete: no issues found."))
            } else {
                showInfo(L("Code review complete: %@ finding(s) to review.", result.findings.count))
            }
            return result
        } catch {
            showError(L("Couldn't run AI code review. %@", error.localizedDescription))
            return nil
        }
    }

    // MARK: - Local CLI Session Discovery, Import & Terminal Handoff

    public func refreshCodeCLISessions(provider: String = "all") async {
        isLoadingCodeCLISessions = true
        defer { isLoadingCodeCLISessions = false }
        do {
            codeCLISessions = try await codeTransport(local: true)
                .fetchCodeCLISessions(provider: provider, limit: 50)
        } catch {
            codeCLISessions = []
        }
    }

    @discardableResult
    public func importCodeCLISession(_ session: CodeCLISessionSummary) async -> CodeThread? {
        do {
            let res = try await codeTransport(local: true).importCodeCLISession(
                provider: session.provider,
                sessionId: session.id,
                cwd: session.cwd,
                sourcePath: session.sourcePath
            )
            await refreshCodeState()
            codeMessagesByThread[res.thread.id] = res.messages
            await selectCodeThread(res.thread)
            isCLISessionImportSheetPresented = false
            showInfo(L("Imported %@ CLI session.", session.provider.uppercased()))
            return res.thread
        } catch {
            showError(L("Couldn't import CLI session. %@", error.localizedDescription))
            return nil
        }
    }

    public func fetchCodeCLIHandoff(threadId: String) async -> CodeCLISessionHandoff? {
        do {
            return try await codeTransport(local: isLocalCodeThread(threadId))
                .fetchCodeCLIHandoff(threadId: threadId)
        } catch {
            showError(L("Couldn't get terminal resume command. %@", error.localizedDescription))
            return nil
        }
    }

    // MARK: - Advanced Terminal (Split Panes, Search, Links, Mouse) & Preview URL Detection

    public func openCodeTerminalSplit(primaryKey: String, projectId: String, threadId: String?) async {
        if let existing = codeTerminalSplitKeyByPrimary[primaryKey], !existing.isEmpty {
            return
        }
        let splitKey = "\(primaryKey)|split:\(UUID().uuidString.prefix(6))"
        codeTerminalSplitKeyByPrimary[primaryKey] = splitKey
        await ensureCodeTerminalSession(sessionKey: splitKey, projectId: projectId, threadId: threadId, cols: 80, rows: 24)
    }

    public func closeCodeTerminalSplit(primaryKey: String, projectId: String) async {
        guard let splitKey = codeTerminalSplitKeyByPrimary.removeValue(forKey: primaryKey) else { return }
        await closeCodeTerminalSession(sessionKey: splitKey, projectId: projectId)
    }

    public func searchCodeTerminal(sessionKey: String, query: String, caseSensitive: Bool = false) -> [TerminalSearchMatch] {
        guard let screen = codeTerminalScreens[sessionKey] else { return [] }
        return screen.search(query: query, caseSensitive: caseSensitive)
    }

    public func detectCodeTerminalLinks(sessionKey: String) -> [TerminalLinkMatch] {
        guard let screen = codeTerminalScreens[sessionKey] else { return [] }
        return screen.detectLinks()
    }

    public func recordPreviewConsoleEntry(projectId: String, entry: CodePreviewConsoleEntry) {
        var list = codePreviewConsoleByProject[projectId] ?? []
        list.append(entry)
        if list.count > 200 {
            list.removeFirst(list.count - 200)
        }
        codePreviewConsoleByProject[projectId] = list
    }

    public func clearPreviewConsoleEntries(projectId: String) {
        codePreviewConsoleByProject[projectId] = []
    }

    func detectPreviewURLFromTerminal(key: String, text: String) {
        guard let session = codeTerminalSessions[key] else { return }
        let projectId = session.projectId
        guard !projectId.isEmpty else { return }
        let pattern = #"https?://(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\]):\d{2,5}(?:/[^\s"'<>]*)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard let last = matches.last else { return }
        var urlString = ns.substring(with: last.range)
        urlString = urlString.replacingOccurrences(of: "0.0.0.0", with: "localhost")
        urlString = urlString.replacingOccurrences(of: "[::1]", with: "localhost")
        if codeDetectedPreviewURLByProject[projectId] != urlString {
            codeDetectedPreviewURLByProject[projectId] = urlString
        }
    }
}
