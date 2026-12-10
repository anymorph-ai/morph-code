import Foundation

public struct CodeCLISessionImportResponse: Codable, Sendable, Equatable {
    public let project: CodeProject
    public let thread: CodeThread
    public let messages: [CodeMessage]

    public init(project: CodeProject, thread: CodeThread, messages: [CodeMessage]) {
        self.project = project
        self.thread = thread
        self.messages = messages
    }
}

public protocol MorphTransport: Sendable {
    /// Mints a short-lived Azure OpenAI Realtime transcription session for live voice dictation.
    func createVoiceTranscriptionSession(_ request: VoiceTranscriptionSessionRequest) async throws -> VoiceTranscriptionSession
    /// Dynamic user-registered custom LLM providers (OpenRouter, Groq, xAI, Ollama, Anthropic-compatible, etc.).
    func fetchCustomProviders() async throws -> CustomProvidersListResponse
    func upsertCustomProvider(_ request: UpsertCustomProviderRequest) async throws -> UpsertCustomProviderResponse
    func deleteCustomProvider(id: String) async throws
    func discoverCustomProviderModels(id: String, save: Bool) async throws -> DiscoverCustomProviderModelsResponse
    func fetchProviderKeys() async throws -> ProviderKeysStatusResponse
    func setProviderKey(provider: String, apiKey: String?, baseURL: String?) async throws -> ProviderKeysStatusResponse
    // Morph Code workspace
    func fetchCodeState() async throws -> MorphCodeStateSnapshot
    func fetchCodeModels() async throws -> [CodeModelOption]
    func createCodeProject(
        name: String,
        workspacePath: String?,
        repoUrl: String?,
        defaultTarget: CodeExecutionTarget,
        defaultModel: String
    ) async throws -> CodeProject
    func deleteCodeProject(id: String) async throws
    func createCodeThread(
        projectId: String,
        title: String,
        model: String,
        executionTarget: CodeExecutionTarget,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?,
        worktree: Bool,
        baseBranch: String?,
        titleStyle: CodeTitleStyle?,
        titleFormat: String?
    ) async throws -> CodeThread
    func deleteCodeThread(id: String) async throws
    func fetchCodeMessages(threadId: String) async throws -> CodeThreadMessagesResponse
    func sendCodeMessage(
        threadId: String,
        prompt: String,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeSendMessageResponse
    func execCodeCommand(projectId: String, threadId: String?, command: String) async throws -> CodeExecResponse
    func decideCodeApproval(id: String, decision: String) async throws -> CodeApproval
    func streamCodeThread(threadId: String) -> AsyncStream<CodeStreamEvent>
    func cancelCodeThread(threadId: String) async throws
    func markCodeThreadRead(threadId: String) async throws
    // Scheduled tasks
    func createCodeSchedule(_ input: CodeScheduleInput) async throws -> CodeSchedule
    func updateCodeSchedule(id: String, _ input: CodeScheduleInput) async throws -> CodeSchedule
    func deleteCodeSchedule(id: String) async throws
    /// Runs a scheduled task now without moving its next run.
    func runCodeSchedule(id: String) async throws -> CodeScheduleRunResponse
    /// Marks a thread's last turn as not seen yet, the way Mail marks a message unread.
    func markCodeThreadUnread(threadId: String) async throws -> CodeThread
    /// Puts a thread away (`archived` true) or brings it back into the list.
    func archiveCodeThread(threadId: String, archived: Bool) async throws -> CodeThread
    func renameCodeThread(threadId: String, title: String) async throws -> CodeThread
    /// Sends a request to a thread whose turn may be running: into that turn or after it, as mode says. A thread
    /// with no turn running starts one with it.
    func sendCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeFollowUpResponse
    func editCodeQueueItem(threadId: String, itemId: String, prompt: String) async throws -> CodeThread
    func deleteCodeQueueItem(threadId: String, itemId: String) async throws -> CodeThread
    /// Puts the listed queued requests first, in that order.
    func reorderCodeQueue(threadId: String, ids: [String]) async throws -> CodeThread
    /// Sends a queued request without waiting for the running turn to end.
    func sendCodeQueueItemNow(threadId: String, itemId: String) async throws -> CodeFollowUpResponse
    /// Edits a request: the conversation goes back to before it, with the files when restoreFiles is set, and the
    /// edited request runs from there.
    func rewindCodeThread(
        threadId: String,
        messageId: String,
        prompt: String,
        restoreFiles: Bool,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeRewindResponse
    /// Puts back the files the turn or revert behind a message changed.
    func revertCodeTurn(threadId: String, messageId: String) async throws -> CodeRevertResponse
    func uploadCodeFile(projectId: String, threadId: String?, name: String, mimeType: String, dataBase64: String) async throws -> CodeUploadResponse
    func searchCodeFiles(projectId: String, threadId: String?, query: String) async throws -> [String]
    func fetchCodeGitStatus(projectId: String, threadId: String?) async throws -> CodeGitStatus
    func createCodeWorktree(projectId: String, branch: String, baseBranch: String?, createThread: Bool, model: String?) async throws -> CodeWorktreeResponse
    func checkoutCodeBranch(projectId: String, threadId: String?, branch: String) async throws -> CodeGitStatus
    func revertCodeFile(projectId: String, threadId: String?, path: String) async throws -> CodeGitStatus
    func fetchCodeGitFileDiff(projectId: String, threadId: String?, path: String, staged: Bool) async throws -> CodeGitFileDiff
    func stageCodeGit(projectId: String, threadId: String?, path: String?, all: Bool, hunkIndex: Int?) async throws -> CodeGitStatus
    func unstageCodeGit(projectId: String, threadId: String?, path: String?, all: Bool, hunkIndex: Int?) async throws -> CodeGitStatus
    func discardCodeGitHunk(projectId: String, threadId: String?, path: String, hunkIndex: Int) async throws -> CodeGitStatus
    func commitCodeGit(projectId: String, threadId: String?, message: String) async throws -> CodeGitCommitResponse
    func answerCodeQuestion(questionId: String, action: String, answers: [String: [String]]) async throws -> CodeUserQuestion
    func forkCodeThread(threadId: String, messageId: String?, title: String?) async throws -> CodeForkThreadResponse
    func createCodeTerminalSession(projectId: String, threadId: String?, cols: Int, rows: Int) async throws -> CodeTerminalSession
    func streamCodeTerminalSession(sessionId: String) -> AsyncStream<CodeTerminalStreamEvent>
    func sendCodeTerminalInput(sessionId: String, data: String) async throws
    func resizeCodeTerminalSession(sessionId: String, cols: Int, rows: Int) async throws
    func closeCodeTerminalSession(sessionId: String) async throws
    func fetchRawData(path: String) async throws -> Data
    // Morph Code multi-account pool management & interactive login
    func refreshCodeAccountQuotas(provider: String?) async throws -> CodeQuotaRefreshResponse
    func startCodeAccountLogin(provider: String, email: String?, plan: String?, proxyUrl: String?, isOwnerSeat: Bool, forwardTo: CodeAccountLoginForwardTarget?) async throws -> CodeAccountLoginSession
    func fetchCodeAccountLogin(sessionId: String) async throws -> CodeAccountLoginSession
    func completeCodeAccountLogin(sessionId: String, code: String) async throws -> CodeAccountLoginResponse
    func cancelCodeAccountLogin(sessionId: String) async throws -> CodeAccountLoginSession
    func importLocalCodeAccount(provider: String, proxyUrl: String?, isOwnerSeat: Bool) async throws -> CodeAccountsResponse
    func addCodeAccountKey(provider: String, email: String, apiKey: String, proxyUrl: String?, isOwnerSeat: Bool) async throws -> CodeAccountsResponse
    func setCodeAccountPaused(id: String, paused: Bool) async throws -> CodeAccountView
    func clearCodeAccountCooldown(id: String) async throws -> CodeAccountView
    func setCodeAccountProxy(id: String, proxyUrl: String) async throws -> CodeAccountView
    func setCodeAccountOwnerSeat(id: String, isOwnerSeat: Bool) async throws -> CodeAccountView
    func pinCodeAccount(provider: String, accountId: String) async throws -> CodeAccountsResponse
    func deleteCodeAccount(id: String) async throws
    // Production coding agent parity: context compaction, export, paged history, pins, approval rules, full git,
    // workspace browsing, skills, the editable harness and project scripts.
    func compactCodeThread(threadId: String) async throws -> CodeCompactThreadResponse
    func exportCodeThread(threadId: String) async throws -> CodeThreadExportResponse
    /// One page of a thread's conversation: the `limit` messages before the message `before`, or the latest ones.
    func fetchCodeMessagesPage(threadId: String, before: String?, limit: Int?) async throws -> CodeThreadMessagesResponse
    /// Forks a thread up to a message, in a new worktree on its own branch when `createWorktree` is set.
    func forkCodeThread(threadId: String, upToMessageId: String?, createWorktree: Bool, branch: String?, baseBranch: String?) async throws -> CodeForkThreadResponse
    /// Opens a side chat on a thread: a hidden, read-only child thread that starts from the thread's context. A nil
    /// model or effort takes the thread's.
    func createCodeSideChat(threadId: String, model: String?, effort: CodeReasoningEffort?) async throws -> CodeThread
    /// Continues a side chat as a thread of its own, with the parent's conversation it knew in front of its messages.
    func promoteCodeSideChat(threadId: String) async throws -> CodeForkThreadResponse
    func updateCodeThreadPinned(threadId: String, pinned: Bool) async throws -> CodeThread
    /// Decides an approval with a note the agent reads, or with `allow_prefix` and the prefix to remember. `scope` is
    /// "project" or "global" for a prefix rule.
    func decideCodeApproval(id: String, decision: String, reason: String?, prefix: String?, scope: String?) async throws -> CodeApproval
    func fetchCodeApprovalRules() async throws -> [CodeApprovalRule]
    func createCodeApprovalRule(projectId: String?, actionKind: String?, prefix: String) async throws -> CodeApprovalRule
    func deleteCodeApprovalRule(id: String) async throws
    func gitPush(projectId: String, threadId: String?, remote: String?, branch: String?, setUpstream: Bool, forceWithLease: Bool) async throws -> CodeGitOpResponse
    func gitPull(projectId: String, threadId: String?, rebase: Bool) async throws -> CodeGitOpResponse
    func gitFetch(projectId: String, threadId: String?) async throws -> CodeGitOpResponse
    /// `action` is push, pop, apply, drop or list.
    func gitStash(projectId: String, threadId: String?, action: String, message: String?, includeUntracked: Bool) async throws -> CodeGitOpResponse
    func fetchCodeGitBranchDiff(projectId: String, threadId: String?, base: String?) async throws -> CodeGitBranchDiff
    func generateCodeCommitMessage(projectId: String, threadId: String?, stagedOnly: Bool) async throws -> String
    func commitCodeGit(projectId: String, threadId: String?, message: String, amend: Bool) async throws -> CodeGitCommitResponse
    func fetchCodeGitPR(projectId: String, threadId: String?) async throws -> CodeGitPRStatusResponse
    func createCodeGitPR(projectId: String, threadId: String?, title: String, body: String, base: String?, draft: Bool) async throws -> CodeGitOpResponse
    /// `method` is merge, squash or rebase.
    func mergeCodeGitPR(projectId: String, threadId: String?, number: Int?, method: String, deleteBranch: Bool) async throws -> CodeGitOpResponse
    func createCodeWorktree(projectId: String, branch: String, baseBranch: String?, threadId: String?, copyEnv: Bool, runSetup: Bool) async throws -> CodeWorktreeResponse
    func removeCodeWorktree(projectId: String, worktreePath: String, branch: String?, deleteBranch: Bool, force: Bool) async throws -> CodeGitOpResponse
    /// Brings a worktree's work onto `targetBranch`. `mode` is merge, squash or cherry-pick.
    func applyCodeWorktree(projectId: String, threadId: String?, worktreePath: String, targetBranch: String?, mode: String) async throws -> CodeGitOpResponse
    func fetchCodeWorkspaceTree(projectId: String, threadId: String?, path: String?) async throws -> CodeWorkspaceTreeResponse
    func fetchCodeSkills(projectId: String?) async throws -> [CodeSkillItem]
    func saveCodeSkill(name: String, description: String, content: String, projectId: String?) async throws -> CodeSkillItem
    func deleteCodeSkill(name: String, projectId: String?) async throws
    func fetchCodeHarnessConfig(projectId: String?) async throws -> CodeHarnessConfig
    func saveCodeHarnessConfig(projectId: String?, agentsMd: String?, projectAgentsMd: String?, mcpServers: [CodeMCPServerConfig]?) async throws -> CodeHarnessConfig
    /// Saves the harness settings with the hooks, permission rules, auto-compact and network sandbox. A nil field
    /// leaves the saved value as it is.
    func saveCodeHarnessConfig(
        projectId: String?,
        agentsMd: String?,
        projectAgentsMd: String?,
        mcpServers: [CodeMCPServerConfig]?,
        hooks: [CodeHarnessHook]?,
        permissionRules: [CodeHarnessPermissionRule]?,
        autoCompactEnabled: Bool?,
        autoCompactTokens: Int?,
        networkSandbox: String?
    ) async throws -> CodeHarnessConfig
    func saveCodeProviderHarnesses(_ providerHarnesses: [String: String]) async throws -> CodeHarnessConfig
    func saveCodeOrchestratorConfig(
        orchestratorModel: String?,
        workerDefaultModel: String?,
        workerEffort: String?,
        workerHarnesses: [String: String]?
    ) async throws -> CodeHarnessConfig
    func fetchCodeProjectScripts(projectId: String) async throws -> [CodeProjectScript]
    func saveCodeProjectScripts(projectId: String, scripts: [CodeProjectScript]) async throws -> [CodeProjectScript]
    func runCodeProjectScript(projectId: String, scriptId: String, threadId: String?) async throws -> CodeExecResponse
    func fetchCodeDaemonHealth() async throws -> CodeDaemonHealth
    // Parity v2: plan approvals, PR review and CI logs, commit history, AI review and CLI sessions.
    /// Decides an approval as before. A plan approval also carries the access mode the thread switches to and whether
    /// the conversation so far is cleared.
    func decideCodeApproval(
        id: String,
        decision: String,
        reason: String?,
        prefix: String?,
        scope: String?,
        targetAccessMode: CodeAccessMode?,
        clearContext: Bool?
    ) async throws -> CodeApproval
    /// The pull request of the thread's branch, or PR `number`, with its body, review threads and comments.
    func fetchCodeGitPRDetails(projectId: String, threadId: String?, number: Int?) async throws -> CodeGitPRDetails
    /// The log of a PR's failing check, or of `check`, cut to its last `tailLines` lines.
    func fetchCodeGitPRCILogs(projectId: String, threadId: String?, number: Int?, check: String?, tailLines: Int?) async throws -> CodeGitCILogResponse
    /// Replies on a review thread, resolving it when `resolve` is set, or comments on the PR when there is no thread.
    func replyCodeGitPR(projectId: String, threadId: String?, number: Int?, reviewThreadId: String?, body: String, resolve: Bool) async throws -> CodeGitOpResponse
    func fetchCodeGitLog(projectId: String, threadId: String?, limit: Int) async throws -> [CodeGitCommitEntry]
    func fetchCodeGitCommitDiff(projectId: String, threadId: String?, sha: String) async throws -> CodeGitCommitDiff
    /// Asks a model to review the changes. `scope` is working (uncommitted changes) or branch (against `baseBranch`).
    func runCodeGitReview(projectId: String, threadId: String?, scope: String, baseBranch: String?) async throws -> CodeReviewResponse
    /// Claude Code and Codex CLI sessions on the machine. `provider` is claude, codex or all.
    func fetchCodeCLISessions(provider: String, limit: Int) async throws -> [CodeCLISessionSummary]
    func importCodeCLISession(provider: String, sessionId: String, cwd: String, sourcePath: String?) async throws -> CodeCLISessionImportResponse
    /// The CLI command that continues a thread in its own CLI, when there is one.
    func fetchCodeCLIHandoff(threadId: String) async throws -> CodeCLISessionHandoff
    // Wave 1A/1B T3 Code parity: direct token, settle/snooze, title regen, delegation, PR watch/guide, events, one-shot schedules.
    func fetchCodeState(timeoutInterval: TimeInterval?) async throws -> MorphCodeStateSnapshot
    func settleCodeThread(threadId: String, settled: Bool) async throws -> CodeThread
    func snoozeCodeThread(threadId: String, until: String?) async throws -> CodeThread
    func regenerateCodeThreadTitle(threadId: String) async throws -> CodeThread
    func delegateCodeTask(
        parentThreadId: String,
        prompt: String,
        worktree: Bool,
        model: String?,
        effort: String?,
        accessMode: String?
    ) async throws -> CodeThread
    func fetchCodeChildThreads(parentThreadId: String) async throws -> [CodeThread]
    func mergeBackCodeThread(sourceThreadId: String, targetThreadId: String) async throws
    func watchCodePR(threadId: String, url: String?, repo: String?, number: Int?, until: String) async throws -> CodeThread
    func unwatchCodePR(threadId: String, url: String?, number: Int?) async throws -> CodeThread
    func fetchCodePRGuide(threadId: String, generate: Bool) async throws -> CodePRGuide
    func streamCodeEvents() -> AsyncThrowingStream<String, Error>
    func createOneShotCodeSchedule(
        title: String,
        prompt: String,
        projectId: String,
        threadId: String?,
        runAt: String?,
        afterSeconds: Int?,
        timezone: String?,
        model: String?,
        reasoningEffort: CodeReasoningEffort?,
        accessMode: CodeAccessMode?
    ) async throws -> CodeSchedule
}

/// Transports that predate the personal inbox (test doubles) answer these with an explicit failure.
public extension MorphTransport {
    func createVoiceTranscriptionSession(_ request: VoiceTranscriptionSessionRequest) async throws -> VoiceTranscriptionSession {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCustomProviders() async throws -> CustomProvidersListResponse {
        CustomProvidersListResponse(providers: [], presets: [])
    }
    func upsertCustomProvider(_ request: UpsertCustomProviderRequest) async throws -> UpsertCustomProviderResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCustomProvider(id: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func discoverCustomProviderModels(id: String, save: Bool) async throws -> DiscoverCustomProviderModelsResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchProviderKeys() async throws -> ProviderKeysStatusResponse {
        ProviderKeysStatusResponse()
    }
    func setProviderKey(provider: String, apiKey: String?, baseURL: String?) async throws -> ProviderKeysStatusResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeState() async throws -> MorphCodeStateSnapshot {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeModels() async throws -> [CodeModelOption] {
        CodeModelOption.catalog
    }
    func createCodeProject(
        name: String,
        workspacePath: String? = nil,
        repoUrl: String? = nil,
        defaultTarget: CodeExecutionTarget,
        defaultModel: String
    ) async throws -> CodeProject {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCodeProject(id: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func createCodeThread(
        projectId: String,
        title: String,
        model: String,
        executionTarget: CodeExecutionTarget,
        accessMode: CodeAccessMode? = nil,
        reasoningEffort: CodeReasoningEffort? = nil,
        worktree: Bool = false,
        baseBranch: String? = nil,
        titleStyle: CodeTitleStyle? = nil,
        titleFormat: String? = nil
    ) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCodeThread(id: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeMessages(threadId: String) async throws -> CodeThreadMessagesResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func sendCodeMessage(
        threadId: String,
        prompt: String,
        images: [CodeImageAttachment]? = nil,
        model: String? = nil,
        executionTarget: CodeExecutionTarget? = nil,
        accessMode: CodeAccessMode? = nil,
        reasoningEffort: CodeReasoningEffort? = nil
    ) async throws -> CodeSendMessageResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func execCodeCommand(projectId: String, threadId: String?, command: String) async throws -> CodeExecResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func decideCodeApproval(id: String, decision: String) async throws -> CodeApproval {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func streamCodeThread(threadId: String) -> AsyncStream<CodeStreamEvent> {
        AsyncStream { $0.finish() }
    }
    func cancelCodeThread(threadId: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func markCodeThreadRead(threadId: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func createCodeSchedule(_ input: CodeScheduleInput) async throws -> CodeSchedule {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func updateCodeSchedule(id: String, _ input: CodeScheduleInput) async throws -> CodeSchedule {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCodeSchedule(id: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func runCodeSchedule(id: String) async throws -> CodeScheduleRunResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func markCodeThreadUnread(threadId: String) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func archiveCodeThread(threadId: String, archived: Bool) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func renameCodeThread(threadId: String, title: String) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func sendCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeFollowUpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func editCodeQueueItem(threadId: String, itemId: String, prompt: String) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCodeQueueItem(threadId: String, itemId: String) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func reorderCodeQueue(threadId: String, ids: [String]) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func sendCodeQueueItemNow(threadId: String, itemId: String) async throws -> CodeFollowUpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func rewindCodeThread(
        threadId: String,
        messageId: String,
        prompt: String,
        restoreFiles: Bool,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeRewindResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func revertCodeTurn(threadId: String, messageId: String) async throws -> CodeRevertResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func uploadCodeFile(projectId: String, threadId: String?, name: String, mimeType: String, dataBase64: String) async throws -> CodeUploadResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func searchCodeFiles(projectId: String, threadId: String?, query: String) async throws -> [String] {
        []
    }
    func fetchCodeGitStatus(projectId: String, threadId: String?) async throws -> CodeGitStatus {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func createCodeWorktree(projectId: String, branch: String, baseBranch: String?, createThread: Bool, model: String?) async throws -> CodeWorktreeResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func checkoutCodeBranch(projectId: String, threadId: String?, branch: String) async throws -> CodeGitStatus {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func revertCodeFile(projectId: String, threadId: String?, path: String) async throws -> CodeGitStatus {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeGitFileDiff(projectId: String, threadId: String?, path: String, staged: Bool) async throws -> CodeGitFileDiff {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func stageCodeGit(projectId: String, threadId: String?, path: String?, all: Bool, hunkIndex: Int?) async throws -> CodeGitStatus {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func unstageCodeGit(projectId: String, threadId: String?, path: String?, all: Bool, hunkIndex: Int?) async throws -> CodeGitStatus {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func discardCodeGitHunk(projectId: String, threadId: String?, path: String, hunkIndex: Int) async throws -> CodeGitStatus {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func commitCodeGit(projectId: String, threadId: String?, message: String) async throws -> CodeGitCommitResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func answerCodeQuestion(questionId: String, action: String, answers: [String: [String]]) async throws -> CodeUserQuestion {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func forkCodeThread(threadId: String, messageId: String?, title: String?) async throws -> CodeForkThreadResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func createCodeTerminalSession(projectId: String, threadId: String?, cols: Int, rows: Int) async throws -> CodeTerminalSession {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func streamCodeTerminalSession(sessionId: String) -> AsyncStream<CodeTerminalStreamEvent> {
        AsyncStream { $0.finish() }
    }
    func sendCodeTerminalInput(sessionId: String, data: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func resizeCodeTerminalSession(sessionId: String, cols: Int, rows: Int) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func closeCodeTerminalSession(sessionId: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchRawData(path: String) async throws -> Data {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func refreshCodeAccountQuotas(provider: String? = nil) async throws -> CodeQuotaRefreshResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func startCodeAccountLogin(provider: String, email: String? = nil, plan: String? = nil, proxyUrl: String? = nil, isOwnerSeat: Bool = false, forwardTo: CodeAccountLoginForwardTarget? = nil) async throws -> CodeAccountLoginSession {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeAccountLogin(sessionId: String) async throws -> CodeAccountLoginSession {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func completeCodeAccountLogin(sessionId: String, code: String) async throws -> CodeAccountLoginResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func cancelCodeAccountLogin(sessionId: String) async throws -> CodeAccountLoginSession {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func importLocalCodeAccount(provider: String, proxyUrl: String? = nil, isOwnerSeat: Bool = false) async throws -> CodeAccountsResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func addCodeAccountKey(provider: String, email: String, apiKey: String, proxyUrl: String? = nil, isOwnerSeat: Bool = false) async throws -> CodeAccountsResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func setCodeAccountPaused(id: String, paused: Bool) async throws -> CodeAccountView {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func clearCodeAccountCooldown(id: String) async throws -> CodeAccountView {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func setCodeAccountProxy(id: String, proxyUrl: String) async throws -> CodeAccountView {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func setCodeAccountOwnerSeat(id: String, isOwnerSeat: Bool) async throws -> CodeAccountView {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func pinCodeAccount(provider: String, accountId: String) async throws -> CodeAccountsResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCodeAccount(id: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func compactCodeThread(threadId: String) async throws -> CodeCompactThreadResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func exportCodeThread(threadId: String) async throws -> CodeThreadExportResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    /// A transport without pages answers the first page with the whole conversation.
    func fetchCodeMessagesPage(threadId: String, before: String?, limit: Int?) async throws -> CodeThreadMessagesResponse {
        guard before == nil else { throw SyncError.httpStatus(501, "unsupported") }
        return try await fetchCodeMessages(threadId: threadId)
    }
    /// A plain fork goes through the older fork call; one in a new worktree needs a transport that knows it.
    func forkCodeThread(threadId: String, upToMessageId: String?, createWorktree: Bool, branch: String?, baseBranch: String?) async throws -> CodeForkThreadResponse {
        guard !createWorktree, branch == nil, baseBranch == nil else { throw SyncError.httpStatus(501, "unsupported") }
        return try await forkCodeThread(threadId: threadId, messageId: upToMessageId, title: nil)
    }
    func createCodeSideChat(threadId: String, model: String?, effort: CodeReasoningEffort?) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func promoteCodeSideChat(threadId: String) async throws -> CodeForkThreadResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func updateCodeThreadPinned(threadId: String, pinned: Bool) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    /// A decision with no note or prefix goes through the older decide call.
    func decideCodeApproval(id: String, decision: String, reason: String?, prefix: String?, scope: String?) async throws -> CodeApproval {
        guard reason == nil, prefix == nil, scope == nil else { throw SyncError.httpStatus(501, "unsupported") }
        return try await decideCodeApproval(id: id, decision: decision)
    }
    func fetchCodeApprovalRules() async throws -> [CodeApprovalRule] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func createCodeApprovalRule(projectId: String?, actionKind: String?, prefix: String) async throws -> CodeApprovalRule {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCodeApprovalRule(id: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func gitPush(projectId: String, threadId: String?, remote: String?, branch: String?, setUpstream: Bool, forceWithLease: Bool) async throws -> CodeGitOpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func gitPull(projectId: String, threadId: String?, rebase: Bool) async throws -> CodeGitOpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func gitFetch(projectId: String, threadId: String?) async throws -> CodeGitOpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func gitStash(projectId: String, threadId: String?, action: String, message: String?, includeUntracked: Bool) async throws -> CodeGitOpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeGitBranchDiff(projectId: String, threadId: String?, base: String?) async throws -> CodeGitBranchDiff {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func generateCodeCommitMessage(projectId: String, threadId: String?, stagedOnly: Bool) async throws -> String {
        throw SyncError.httpStatus(501, "unsupported")
    }
    /// A plain commit goes through the older commit call; amending needs a transport that knows it.
    func commitCodeGit(projectId: String, threadId: String?, message: String, amend: Bool) async throws -> CodeGitCommitResponse {
        guard !amend else { throw SyncError.httpStatus(501, "unsupported") }
        return try await commitCodeGit(projectId: projectId, threadId: threadId, message: message)
    }
    func fetchCodeGitPR(projectId: String, threadId: String?) async throws -> CodeGitPRStatusResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func createCodeGitPR(projectId: String, threadId: String?, title: String, body: String, base: String?, draft: Bool) async throws -> CodeGitOpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func mergeCodeGitPR(projectId: String, threadId: String?, number: Int?, method: String, deleteBranch: Bool) async throws -> CodeGitOpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    /// A worktree for no thread goes through the older worktree call, which neither copies env files nor runs setup.
    func createCodeWorktree(projectId: String, branch: String, baseBranch: String?, threadId: String?, copyEnv: Bool, runSetup: Bool) async throws -> CodeWorktreeResponse {
        guard threadId == nil else { throw SyncError.httpStatus(501, "unsupported") }
        return try await createCodeWorktree(projectId: projectId, branch: branch, baseBranch: baseBranch, createThread: false, model: nil)
    }
    func removeCodeWorktree(projectId: String, worktreePath: String, branch: String?, deleteBranch: Bool, force: Bool) async throws -> CodeGitOpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func applyCodeWorktree(projectId: String, threadId: String?, worktreePath: String, targetBranch: String?, mode: String) async throws -> CodeGitOpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeWorkspaceTree(projectId: String, threadId: String?, path: String?) async throws -> CodeWorkspaceTreeResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeSkills(projectId: String?) async throws -> [CodeSkillItem] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func saveCodeSkill(name: String, description: String, content: String, projectId: String?) async throws -> CodeSkillItem {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCodeSkill(name: String, projectId: String?) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeHarnessConfig(projectId: String?) async throws -> CodeHarnessConfig {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func saveCodeHarnessConfig(projectId: String?, agentsMd: String?, projectAgentsMd: String?, mcpServers: [CodeMCPServerConfig]?) async throws -> CodeHarnessConfig {
        throw SyncError.httpStatus(501, "unsupported")
    }
    /// A save with none of the newer fields goes through the save call before them.
    func saveCodeHarnessConfig(
        projectId: String?,
        agentsMd: String?,
        projectAgentsMd: String?,
        mcpServers: [CodeMCPServerConfig]?,
        hooks: [CodeHarnessHook]?,
        permissionRules: [CodeHarnessPermissionRule]?,
        autoCompactEnabled: Bool?,
        autoCompactTokens: Int?,
        networkSandbox: String?
    ) async throws -> CodeHarnessConfig {
        guard hooks == nil, permissionRules == nil, autoCompactEnabled == nil, autoCompactTokens == nil, networkSandbox == nil else {
            throw SyncError.httpStatus(501, "unsupported")
        }
        return try await saveCodeHarnessConfig(projectId: projectId, agentsMd: agentsMd, projectAgentsMd: projectAgentsMd, mcpServers: mcpServers)
    }
    func saveCodeProviderHarnesses(_ providerHarnesses: [String: String]) async throws -> CodeHarnessConfig {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func saveCodeOrchestratorConfig(
        orchestratorModel: String?,
        workerDefaultModel: String?,
        workerEffort: String?,
        workerHarnesses: [String: String]?
    ) async throws -> CodeHarnessConfig {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeProjectScripts(projectId: String) async throws -> [CodeProjectScript] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func saveCodeProjectScripts(projectId: String, scripts: [CodeProjectScript]) async throws -> [CodeProjectScript] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func runCodeProjectScript(projectId: String, scriptId: String, threadId: String?) async throws -> CodeExecResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeDaemonHealth() async throws -> CodeDaemonHealth {
        throw SyncError.httpStatus(501, "unsupported")
    }
    /// A decision with no plan fields goes through the decide call before them.
    func decideCodeApproval(
        id: String,
        decision: String,
        reason: String?,
        prefix: String?,
        scope: String?,
        targetAccessMode: CodeAccessMode?,
        clearContext: Bool?
    ) async throws -> CodeApproval {
        guard targetAccessMode == nil, clearContext == nil else { throw SyncError.httpStatus(501, "unsupported") }
        return try await decideCodeApproval(id: id, decision: decision, reason: reason, prefix: prefix, scope: scope)
    }
    func fetchCodeGitPRDetails(projectId: String, threadId: String?, number: Int?) async throws -> CodeGitPRDetails {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeGitPRCILogs(projectId: String, threadId: String?, number: Int?, check: String?, tailLines: Int?) async throws -> CodeGitCILogResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func replyCodeGitPR(projectId: String, threadId: String?, number: Int?, reviewThreadId: String?, body: String, resolve: Bool) async throws -> CodeGitOpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeGitLog(projectId: String, threadId: String?, limit: Int) async throws -> [CodeGitCommitEntry] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeGitCommitDiff(projectId: String, threadId: String?, sha: String) async throws -> CodeGitCommitDiff {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func runCodeGitReview(projectId: String, threadId: String?, scope: String, baseBranch: String?) async throws -> CodeReviewResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeCLISessions(provider: String, limit: Int) async throws -> [CodeCLISessionSummary] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func importCodeCLISession(provider: String, sessionId: String, cwd: String, sourcePath: String?) async throws -> CodeCLISessionImportResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeCLIHandoff(threadId: String) async throws -> CodeCLISessionHandoff {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeState(timeoutInterval: TimeInterval?) async throws -> MorphCodeStateSnapshot {
        try await fetchCodeState()
    }
    func settleCodeThread(threadId: String, settled: Bool) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func snoozeCodeThread(threadId: String, until: String?) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func regenerateCodeThreadTitle(threadId: String) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func delegateCodeTask(
        parentThreadId: String,
        prompt: String,
        worktree: Bool,
        model: String?,
        effort: String?,
        accessMode: String?
    ) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeChildThreads(parentThreadId: String) async throws -> [CodeThread] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func mergeBackCodeThread(sourceThreadId: String, targetThreadId: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func watchCodePR(threadId: String, url: String?, repo: String?, number: Int?, until: String) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func unwatchCodePR(threadId: String, url: String?, number: Int?) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodePRGuide(threadId: String, generate: Bool) async throws -> CodePRGuide {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func streamCodeEvents() -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func createOneShotCodeSchedule(
        title: String,
        prompt: String,
        projectId: String,
        threadId: String? = nil,
        runAt: String? = nil,
        afterSeconds: Int? = nil,
        timezone: String? = nil,
        model: String? = nil,
        reasoningEffort: CodeReasoningEffort? = nil,
        accessMode: CodeAccessMode? = nil
    ) async throws -> CodeSchedule {
        try await createCodeSchedule(
            CodeScheduleInput(
                title: title,
                prompt: prompt,
                projectId: projectId,
                threadId: threadId,
                timezone: timezone,
                model: model,
                reasoningEffort: reasoningEffort,
                accessMode: accessMode,
                enabled: true,
                runAt: runAt,
                afterSeconds: afterSeconds
            )
        )
    }
}

public enum SyncError: Error, LocalizedError, Sendable {
    case httpStatus(Int, String? = nil)

    private static let serverMessages: [String: String] = [
        "bridge_unavailable": "Failed to start the local morphcode daemon.",
        "bridge_unreachable": "The local morphcode daemon is not responding.",
        "folder_not_permitted": "macOS denied access to this folder. Check Privacy & Security permissions.",
        "folder_not_found": "Folder not found.",
        "thread_not_found": "Thread not found. It may have been deleted.",
        "project_not_found": "Project not found. It may have been deleted.",
        "schedule_not_found": "Scheduled task not found.",
        "account_not_found": "Provider account not found.",
        "approval_not_found": "Approval request not found or already resolved.",
        "question_not_found": "Question not found or already answered.",
        "queue_item_not_found": "Queued message not found.",
        "message_not_found": "Message not found.",
        "login_session_not_found": "Login session expired. Please try again.",
        "terminal_not_found": "Terminal session closed. Open a new terminal tab.",
        "thread_busy": "A turn is currently running. Wait for it to finish or cancel it first.",
        "unauthorized": "Unauthorized request.",
        "empty_prompt": "Please enter a prompt.",
        "upload_too_large": "File is too large.",
        "file_too_large": "File is too large.",
        "worktree_needs_a_folder_project": "Worktrees require a local Git folder project.",
    ]

    private static func statusMessage(_ code: Int) -> String {
        switch code {
        case 401:
            return L("Authentication required.")
        case 403:
            return L("Permission denied.")
        case 404:
            return L("Requested item not found.")
        case 409:
            return L("Conflict with another operation. Try again.")
        case 413:
            return L("Payload too large.")
        case 429:
            return L("Rate limit reached. Please try again shortly.")
        case 500...:
            return "The local morphcode daemon encountered an internal error."
        default:
            return L("Request failed.")
        }
    }

    public var errorDescription: String? {
        switch self {
        case .httpStatus(let code, let detail):
            if let detail, let message = Self.serverMessages[detail] {
                return message
            }
            guard let detail, !detail.isEmpty else {
                return Self.statusMessage(code)
            }
            return "\(Self.statusMessage(code)) (\(detail))"
        }
    }
}

private struct ServerErrorEnvelope: Decodable { let error: String }
private struct CodeProjectEnvelope: Decodable { let project: CodeProject }
private struct CodeThreadEnvelope: Decodable { let thread: CodeThread }
private struct CodeScheduleEnvelope: Decodable { let schedule: CodeSchedule }
private struct CodeApprovalEnvelope: Decodable { let approval: CodeApproval }

public final class URLSessionMorphTransport: MorphTransport, Sendable {
    private let baseURL: URL
    private let token: String?
    private let memberId: String
    private let session: URLSession
    private let streamSession: URLSession
    public let selectedMacId: String?

    /// Builds a dedicated URLSession with a generous per-host connection pool so long-lived SSE streams
    /// and interactive RPCs never starve each other on HTTP/1.1 bridges or mobile networks.
    public static func makeDedicatedSession(
        maxConnectionsPerHost: Int = 24,
        timeoutIntervalForRequest: TimeInterval = 30
    ) -> URLSession {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = maxConnectionsPerHost
        config.timeoutIntervalForRequest = timeoutIntervalForRequest
        return URLSession(configuration: config)
    }

    public init(
        baseURL: URL,
        token: String? = nil,
        memberId: String = "local",
        session: URLSession = .shared,
        streamSession: URLSession? = nil,
        selectedMacId: String? = nil
    ) {
        self.baseURL = baseURL
        self.token = token
        self.memberId = memberId
        self.session = session
        self.streamSession = streamSession ?? session
        self.selectedMacId = selectedMacId
    }

    public func createVoiceTranscriptionSession(
        _ request: VoiceTranscriptionSessionRequest
    ) async throws -> VoiceTranscriptionSession {
        try await postJSON(path: "v1/voice/transcription-session", body: request)
    }
    public func fetchCustomProviders() async throws -> CustomProvidersListResponse {
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/providers"), method: "GET")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(CustomProvidersListResponse.self, from: data)
    }

    public func upsertCustomProvider(_ request: UpsertCustomProviderRequest) async throws -> UpsertCustomProviderResponse {
        try await postJSON(path: "v1/code/providers", body: request)
    }

    public func deleteCustomProvider(id: String) async throws {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/providers/\(encoded)"), method: "DELETE")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
    }

    public func discoverCustomProviderModels(id: String, save: Bool) async throws -> DiscoverCustomProviderModelsResponse {
        struct Payload: Encodable { let save: Bool }
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return try await postJSON(path: "v1/code/providers/\(encoded)/discover", body: Payload(save: save))
    }

    public func fetchProviderKeys() async throws -> ProviderKeysStatusResponse {
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/providers/keys"), method: "GET")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(ProviderKeysStatusResponse.self, from: data)
    }

    public func setProviderKey(provider: String, apiKey: String?, baseURL: String?) async throws -> ProviderKeysStatusResponse {
        struct Payload: Encodable {
            let provider: String
            let apiKey: String?
            let baseUrl: String?
        }
        return try await postJSON(
            path: "v1/code/providers/keys",
            body: Payload(provider: provider, apiKey: apiKey, baseUrl: baseURL)
        )
    }
    // MARK: - Morph Code

    public func fetchCodeState() async throws -> MorphCodeStateSnapshot {
        try await fetchCodeState(timeoutInterval: nil)
    }

    public func fetchCodeState(timeoutInterval: TimeInterval?) async throws -> MorphCodeStateSnapshot {
        var req = makeRequest(url: baseURL.appendingPathComponent("v1/code/state"), method: "GET")
        if let timeoutInterval {
            req.timeoutInterval = timeoutInterval
        }
        let (data, response) = try await performRetryableData(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(MorphCodeStateSnapshot.self, from: data)
    }

    public func fetchCodeModels() async throws -> [CodeModelOption] {
        struct ModelsEnvelope: Decodable { let models: [CodeModelOption] }
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/models"), method: "GET")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(ModelsEnvelope.self, from: data).models
    }

    public func createCodeProject(
        name: String,
        workspacePath: String? = nil,
        repoUrl: String? = nil,
        defaultTarget: CodeExecutionTarget,
        defaultModel: String
    ) async throws -> CodeProject {
        struct Payload: Encodable {
            let name: String
            let workspacePath: String?
            let repoUrl: String?
            let defaultTarget: CodeExecutionTarget
            let defaultModel: String
        }
        let res: CodeProjectEnvelope = try await postJSON(
            path: "v1/code/projects",
            body: Payload(name: name, workspacePath: workspacePath, repoUrl: repoUrl, defaultTarget: defaultTarget, defaultModel: defaultModel)
        )
        return res.project
    }

    public func deleteCodeProject(id: String) async throws {
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/projects/\(id)"), method: "DELETE")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
    }

    /// Makes a thread in a project. `worktree` starts it in a new git worktree of the project folder, on a branch
    /// of its own. A thread in the member's conversations gets a folder of its own from the server.
    public func createCodeThread(
        projectId: String,
        title: String,
        model: String,
        executionTarget: CodeExecutionTarget,
        accessMode: CodeAccessMode? = nil,
        reasoningEffort: CodeReasoningEffort? = nil,
        worktree: Bool = false,
        baseBranch: String? = nil,
        titleStyle: CodeTitleStyle? = nil,
        titleFormat: String? = nil
    ) async throws -> CodeThread {
        struct Payload: Encodable {
            let projectId: String
            let title: String
            let model: String
            let executionTarget: CodeExecutionTarget
            let accessMode: CodeAccessMode?
            let reasoningEffort: CodeReasoningEffort?
            let worktree: Bool
            /// The branch a cloud thread in a GitHub repository starts from, the one the Mac has checked out.
            let baseBranch: String?
            let titleStyle: CodeTitleStyle?
            let titleFormat: String?
        }
        let res: CodeThreadEnvelope = try await postJSON(
            path: "v1/code/threads",
            body: Payload(
                projectId: projectId,
                title: title,
                model: model,
                executionTarget: executionTarget,
                accessMode: accessMode,
                reasoningEffort: reasoningEffort,
                worktree: worktree,
                baseBranch: baseBranch,
                titleStyle: titleStyle,
                // Only a custom style has a format.
                titleFormat: titleStyle == .custom ? titleFormat : nil
            ),
            timeoutInterval: worktree ? 120 : 20
        )
        return res.thread
    }

    public func deleteCodeThread(id: String) async throws {
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/threads/\(id)"), method: "DELETE")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
    }

    public func fetchCodeMessages(threadId: String) async throws -> CodeThreadMessagesResponse {
        var req = makeRequest(url: baseURL.appendingPathComponent("v1/code/threads/\(threadId)/messages"), method: "GET")
        req.timeoutInterval = 15
        let (data, response) = try await performRetryableData(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(CodeThreadMessagesResponse.self, from: data)
    }

    /// Starts a turn. The server answers as soon as the turn starts and the reply arrives on the thread's
    /// stream; servers that predate background turns ignore the flag and answer with the reply.
    public func sendCodeMessage(
        threadId: String,
        prompt: String,
        images: [CodeImageAttachment]? = nil,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode? = nil,
        reasoningEffort: CodeReasoningEffort? = nil
    ) async throws -> CodeSendMessageResponse {
        struct Payload: Encodable {
            let prompt: String
            let images: [CodeImageAttachment]?
            let attachments: [CodeImageAttachment]?
            let model: String?
            let executionTarget: CodeExecutionTarget?
            let accessMode: CodeAccessMode?
            let reasoningEffort: CodeReasoningEffort?
            let background: Bool
        }
        let split = Self.splitAttachments(images)
        return try await postJSON(
            path: "v1/code/threads/\(threadId)/messages",
            body: Payload(
                prompt: prompt,
                images: split.images,
                attachments: split.attachments,
                model: model,
                executionTarget: executionTarget,
                accessMode: accessMode,
                reasoningEffort: reasoningEffort,
                background: true
            )
        )
    }

    public func execCodeCommand(projectId: String, threadId: String?, command: String) async throws -> CodeExecResponse {
        struct Payload: Encodable {
            let threadId: String?
            let command: String
        }
        return try await postJSON(
            path: "v1/code/projects/\(projectId)/exec",
            body: Payload(threadId: threadId, command: command)
        )
    }

    public func decideCodeApproval(id: String, decision: String) async throws -> CodeApproval {
        try await decideCodeApproval(id: id, decision: decision, reason: nil, prefix: nil, scope: nil)
    }

    public func decideCodeApproval(id: String, decision: String, reason: String?, prefix: String?, scope: String?) async throws -> CodeApproval {
        try await decideCodeApproval(
            id: id,
            decision: decision,
            reason: reason,
            prefix: prefix,
            scope: scope,
            targetAccessMode: nil,
            clearContext: nil
        )
    }

    public func decideCodeApproval(
        id: String,
        decision: String,
        reason: String?,
        prefix: String?,
        scope: String?,
        targetAccessMode: CodeAccessMode?,
        clearContext: Bool?
    ) async throws -> CodeApproval {
        struct Payload: Encodable {
            let decision: String
            let reason: String?
            let prefix: String?
            let scope: String?
            let targetAccessMode: CodeAccessMode?
            let clearContext: Bool?
        }
        let res: CodeApprovalEnvelope = try await postJSON(
            path: "v1/code/approvals/\(id)/decide",
            body: Payload(
                decision: decision,
                reason: Self.nonEmpty(reason),
                prefix: Self.nonEmpty(prefix),
                scope: Self.nonEmpty(scope),
                targetAccessMode: targetAccessMode,
                clearContext: clearContext
            )
        )
        return res.approval
    }

    /// Streams a thread's turn events: ready with the thread, a snapshot of a running turn, then deltas, steps
    /// and approvals until done or error. The stream ends there or when the connection drops. A thread the server
    /// no longer has, deleted here or on another device, ends it with one gone event instead.
    public func streamCodeThread(threadId: String) -> AsyncStream<CodeStreamEvent> {
        let streamURL = baseURL.appendingPathComponent("v1/code/threads/\(threadId)/stream")
        let authToken = token
        let member = memberId
        let macId = Self.nonEmpty(selectedMacId)
        return AsyncStream { continuation in
            let task = Task {
                var req = URLRequest(url: streamURL)
                req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                req.setValue(member, forHTTPHeaderField: "X-Morph-Member")
                req.setValue(MorphLocalization.acceptLanguageHeader, forHTTPHeaderField: "Accept-Language")
                req.timeoutInterval = 300
                if let authToken {
                    req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
                }
                if let macId {
                    req.setValue(macId, forHTTPHeaderField: "x-morph-mac-id")
                }
                do {
                    let (bytes, response) = try await streamSession.bytes(for: req)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        // 404 thread_not_found means the thread is gone, and the stream says so. Any other refusal
                        // ends the stream like a dropped connection, and the app tries again.
                        if http.statusCode == 404 {
                            var body = Data()
                            for try await byte in bytes {
                                body.append(byte)
                            }
                            if (try? JSONDecoder().decode(ServerErrorEnvelope.self, from: body))?.error == "thread_not_found" {
                                continuation.yield(.gone(threadId: threadId))
                            }
                        }
                        continuation.finish()
                        return
                    }
                    let decoder = JSONDecoder()
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard trimmed.hasPrefix("data:") else { continue }
                        let raw = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        guard let data = raw.data(using: .utf8),
                              let ev = try? decoder.decode(CodeStreamEvent.self, from: data) else { continue }
                        continuation.yield(ev)
                        if ev.type == "done" || ev.type == "error" {
                            break
                        }
                    }
                } catch {
                    // Stream terminated or cancelled.
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func cancelCodeThread(threadId: String) async throws {
        struct Empty: Encodable {}
        try await postNoDecode(path: "v1/code/threads/\(threadId)/cancel", body: Empty(), timeoutInterval: 15)
    }

    /// Marks the thread's finished turns as read, so its tab drops the unread mark on every device.
    public func markCodeThreadRead(threadId: String) async throws {
        var req = makeRequest(url: baseURL.appendingPathComponent("v1/code/threads/\(threadId)"), method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(["unreadCount": 0])
        let (data, response) = try await performRetryableData(for: req)
        try validate(response, data: data)
    }

    public func createCodeSchedule(_ input: CodeScheduleInput) async throws -> CodeSchedule {
        let res: CodeScheduleEnvelope = try await sendJSON("POST", path: "v1/code/schedules", body: input)
        return res.schedule
    }

    public func updateCodeSchedule(id: String, _ input: CodeScheduleInput) async throws -> CodeSchedule {
        let res: CodeScheduleEnvelope = try await sendJSON("PATCH", path: "v1/code/schedules/\(id)", body: input)
        return res.schedule
    }

    public func deleteCodeSchedule(id: String) async throws {
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/schedules/\(id)"), method: "DELETE")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
    }

    public func runCodeSchedule(id: String) async throws -> CodeScheduleRunResponse {
        try await sendJSON("POST", path: "v1/code/schedules/\(id)/run", body: [String: String]())
    }

    public func markCodeThreadUnread(threadId: String) async throws -> CodeThread {
        try await patchCodeThread(threadId: threadId, body: ["unreadCount": 1])
    }

    public func archiveCodeThread(threadId: String, archived: Bool) async throws -> CodeThread {
        try await patchCodeThread(threadId: threadId, body: ["archived": archived])
    }

    public func renameCodeThread(threadId: String, title: String) async throws -> CodeThread {
        try await patchCodeThread(threadId: threadId, body: ["title": title])
    }

    private func patchCodeThread<Body: Encodable>(threadId: String, body: Body) async throws -> CodeThread {
        var req = makeRequest(url: baseURL.appendingPathComponent("v1/code/threads/\(threadId)"), method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(CodeThreadEnvelope.self, from: data).thread
    }

    public func sendCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeFollowUpResponse {
        struct Payload: Encodable {
            let prompt: String
            let images: [CodeImageAttachment]?
            let attachments: [CodeImageAttachment]?
            let model: String?
            let executionTarget: CodeExecutionTarget?
            let accessMode: CodeAccessMode?
            let reasoningEffort: CodeReasoningEffort?
        }
        let split = Self.splitAttachments(images)
        return try await postJSON(
            path: "v1/code/threads/\(threadId)/\(mode.rawValue)",
            body: Payload(
                prompt: prompt,
                images: split.images,
                attachments: split.attachments,
                model: model,
                executionTarget: executionTarget,
                accessMode: accessMode,
                reasoningEffort: reasoningEffort
            ),
            timeoutInterval: 20
        )
    }

    public func editCodeQueueItem(threadId: String, itemId: String, prompt: String) async throws -> CodeThread {
        var req = makeRequest(url: baseURL.appendingPathComponent("v1/code/threads/\(threadId)/queue/\(itemId)"), method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(["prompt": prompt])
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(CodeThreadEnvelope.self, from: data).thread
    }

    public func deleteCodeQueueItem(threadId: String, itemId: String) async throws -> CodeThread {
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/threads/\(threadId)/queue/\(itemId)"), method: "DELETE")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(CodeThreadEnvelope.self, from: data).thread
    }

    public func reorderCodeQueue(threadId: String, ids: [String]) async throws -> CodeThread {
        let res: CodeThreadEnvelope = try await postJSON(path: "v1/code/threads/\(threadId)/queue/reorder", body: ["ids": ids])
        return res.thread
    }

    public func sendCodeQueueItemNow(threadId: String, itemId: String) async throws -> CodeFollowUpResponse {
        struct Empty: Encodable {}
        return try await postJSON(path: "v1/code/threads/\(threadId)/queue/\(itemId)/send", body: Empty())
    }

    public func rewindCodeThread(
        threadId: String,
        messageId: String,
        prompt: String,
        restoreFiles: Bool,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeRewindResponse {
        struct Payload: Encodable {
            let messageId: String
            let prompt: String
            let restoreFiles: Bool
            let model: String?
            let executionTarget: CodeExecutionTarget?
            let accessMode: CodeAccessMode?
            let reasoningEffort: CodeReasoningEffort?
        }
        return try await postJSON(
            path: "v1/code/threads/\(threadId)/rewind",
            body: Payload(
                messageId: messageId,
                prompt: prompt,
                restoreFiles: restoreFiles,
                model: model,
                executionTarget: executionTarget,
                accessMode: accessMode,
                reasoningEffort: reasoningEffort
            )
        )
    }

    public func revertCodeTurn(threadId: String, messageId: String) async throws -> CodeRevertResponse {
        try await postJSON(path: "v1/code/threads/\(threadId)/revert", body: ["messageId": messageId])
    }

    public func uploadCodeFile(
        projectId: String,
        threadId: String?,
        name: String,
        mimeType: String,
        dataBase64: String
    ) async throws -> CodeUploadResponse {
        struct Payload: Encodable {
            let threadId: String?
            let name: String
            let mimeType: String
            let dataBase64: String
        }
        var req = makeRequest(url: baseURL.appendingPathComponent("v1/code/projects/\(projectId)/uploads"), method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 60
        req.httpBody = try JSONEncoder().encode(
            Payload(threadId: threadId, name: name, mimeType: mimeType, dataBase64: dataBase64)
        )
        let (data, response) = try await performRetryableData(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(CodeUploadResponse.self, from: data)
    }

    public func searchCodeFiles(projectId: String, threadId: String?, query: String) async throws -> [String] {
        struct FilesEnvelope: Decodable { let files: [String] }
        var comps = URLComponents(url: baseURL.appendingPathComponent("v1/code/projects/\(projectId)/files"), resolvingAgainstBaseURL: false)!
        var items: [URLQueryItem] = [URLQueryItem(name: "q", value: query)]
        if let threadId, !threadId.isEmpty {
            items.append(URLQueryItem(name: "threadId", value: threadId))
        }
        comps.queryItems = items
        let req = makeRequest(url: comps.url!, method: "GET")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(FilesEnvelope.self, from: data).files
    }

    public func fetchCodeGitStatus(projectId: String, threadId: String?) async throws -> CodeGitStatus {
        struct GitEnvelope: Decodable { let git: CodeGitStatus }
        var comps = URLComponents(url: baseURL.appendingPathComponent("v1/code/projects/\(projectId)/git/status"), resolvingAgainstBaseURL: false)!
        if let threadId, !threadId.isEmpty {
            comps.queryItems = [URLQueryItem(name: "threadId", value: threadId)]
        }
        let req = makeRequest(url: comps.url!, method: "GET")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(GitEnvelope.self, from: data).git
    }

    public func createCodeWorktree(
        projectId: String,
        branch: String,
        baseBranch: String?,
        createThread: Bool,
        model: String?
    ) async throws -> CodeWorktreeResponse {
        struct Payload: Encodable {
            let branch: String
            let baseBranch: String?
            let createThread: Bool
            let model: String?
        }
        return try await postJSON(
            path: "v1/code/projects/\(projectId)/git/worktree",
            body: Payload(branch: branch, baseBranch: baseBranch, createThread: createThread, model: model)
        )
    }

    public func checkoutCodeBranch(projectId: String, threadId: String?, branch: String) async throws -> CodeGitStatus {
        struct Payload: Encodable { let branch: String }
        struct GitEnvelope: Decodable { let git: CodeGitStatus }
        var comps = URLComponents(url: baseURL.appendingPathComponent("v1/code/projects/\(projectId)/git/checkout"), resolvingAgainstBaseURL: false)!
        if let threadId, !threadId.isEmpty {
            comps.queryItems = [URLQueryItem(name: "threadId", value: threadId)]
        }
        var req = makeRequest(url: comps.url!, method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(Payload(branch: branch))
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(GitEnvelope.self, from: data).git
    }

    public func revertCodeFile(projectId: String, threadId: String?, path: String) async throws -> CodeGitStatus {
        struct Payload: Encodable { let path: String }
        struct GitEnvelope: Decodable { let git: CodeGitStatus }
        var comps = URLComponents(url: baseURL.appendingPathComponent("v1/code/projects/\(projectId)/git/revert"), resolvingAgainstBaseURL: false)!
        if let threadId, !threadId.isEmpty {
            comps.queryItems = [URLQueryItem(name: "threadId", value: threadId)]
        }
        var req = makeRequest(url: comps.url!, method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(Payload(path: path))
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(GitEnvelope.self, from: data).git
    }

    public func fetchCodeGitFileDiff(projectId: String, threadId: String?, path: String, staged: Bool = false) async throws -> CodeGitFileDiff {
        struct DiffEnvelope: Decodable { let diff: CodeGitFileDiff }
        var comps = URLComponents(url: baseURL.appendingPathComponent("v1/code/projects/\(projectId)/git/diff"), resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "path", value: path),
            URLQueryItem(name: "staged", value: staged ? "1" : "0"),
        ]
        if let threadId, !threadId.isEmpty {
            items.append(URLQueryItem(name: "threadId", value: threadId))
        }
        comps.queryItems = items
        let req = makeRequest(url: comps.url!, method: "GET")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(DiffEnvelope.self, from: data).diff
    }

    public func stageCodeGit(projectId: String, threadId: String?, path: String? = nil, all: Bool = false, hunkIndex: Int? = nil) async throws -> CodeGitStatus {
        struct Payload: Encodable {
            let path: String?
            let all: Bool
            let hunkIndex: Int?
        }
        struct GitEnvelope: Decodable { let git: CodeGitStatus }
        var comps = URLComponents(url: baseURL.appendingPathComponent("v1/code/projects/\(projectId)/git/stage"), resolvingAgainstBaseURL: false)!
        if let threadId, !threadId.isEmpty {
            comps.queryItems = [URLQueryItem(name: "threadId", value: threadId)]
        }
        var req = makeRequest(url: comps.url!, method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(Payload(path: path, all: all, hunkIndex: hunkIndex))
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(GitEnvelope.self, from: data).git
    }

    public func unstageCodeGit(projectId: String, threadId: String?, path: String? = nil, all: Bool = false, hunkIndex: Int? = nil) async throws -> CodeGitStatus {
        struct Payload: Encodable {
            let path: String?
            let all: Bool
            let hunkIndex: Int?
        }
        struct GitEnvelope: Decodable { let git: CodeGitStatus }
        var comps = URLComponents(url: baseURL.appendingPathComponent("v1/code/projects/\(projectId)/git/unstage"), resolvingAgainstBaseURL: false)!
        if let threadId, !threadId.isEmpty {
            comps.queryItems = [URLQueryItem(name: "threadId", value: threadId)]
        }
        var req = makeRequest(url: comps.url!, method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(Payload(path: path, all: all, hunkIndex: hunkIndex))
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(GitEnvelope.self, from: data).git
    }

    public func discardCodeGitHunk(projectId: String, threadId: String?, path: String, hunkIndex: Int) async throws -> CodeGitStatus {
        struct Payload: Encodable {
            let path: String
            let hunkIndex: Int
        }
        struct GitEnvelope: Decodable { let git: CodeGitStatus }
        var comps = URLComponents(url: baseURL.appendingPathComponent("v1/code/projects/\(projectId)/git/discard-hunk"), resolvingAgainstBaseURL: false)!
        if let threadId, !threadId.isEmpty {
            comps.queryItems = [URLQueryItem(name: "threadId", value: threadId)]
        }
        var req = makeRequest(url: comps.url!, method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(Payload(path: path, hunkIndex: hunkIndex))
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(GitEnvelope.self, from: data).git
    }

    public func commitCodeGit(projectId: String, threadId: String?, message: String) async throws -> CodeGitCommitResponse {
        try await commitCodeGit(projectId: projectId, threadId: threadId, message: message, amend: false)
    }

    /// Commits what is staged, or rewrites the last commit with `amend`. The amend flag is sent only when set.
    public func commitCodeGit(projectId: String, threadId: String?, message: String, amend: Bool) async throws -> CodeGitCommitResponse {
        struct Payload: Encodable {
            let message: String
            let amend: Bool?
        }
        let data = try await sendData(
            "POST",
            path: "v1/code/projects/\(projectId)/git/commit",
            query: [("threadId", threadId)],
            body: Payload(message: message, amend: amend ? true : nil)
        )
        return try JSONDecoder().decode(CodeGitCommitResponse.self, from: data)
    }

    public func answerCodeQuestion(questionId: String, action: String = "accept", answers: [String: [String]]) async throws -> CodeUserQuestion {
        struct Payload: Encodable {
            let action: String
            let answers: [String: [String]]
        }
        struct QuestionEnvelope: Decodable { let question: CodeUserQuestion }
        let res: QuestionEnvelope = try await postJSON(
            path: "v1/code/questions/\(questionId)/answer",
            body: Payload(action: action, answers: answers),
            timeoutInterval: 20
        )
        return res.question
    }

    public func forkCodeThread(threadId: String, messageId: String? = nil, title: String? = nil) async throws -> CodeForkThreadResponse {
        struct Payload: Encodable {
            let messageId: String?
            let title: String?
        }
        return try await postJSON(
            path: "v1/code/threads/\(threadId)/fork",
            body: Payload(messageId: messageId, title: title)
        )
    }

    public func createCodeTerminalSession(projectId: String, threadId: String?, cols: Int = 100, rows: Int = 28) async throws -> CodeTerminalSession {
        struct Payload: Encodable {
            let threadId: String?
            let cols: Int
            let rows: Int
        }
        struct SessionEnvelope: Decodable { let session: CodeTerminalSession }
        let res: SessionEnvelope = try await postJSON(
            path: "v1/code/projects/\(projectId)/terminal/sessions",
            body: Payload(threadId: threadId, cols: cols, rows: rows)
        )
        return res.session
    }

    public func streamCodeTerminalSession(sessionId: String) -> AsyncStream<CodeTerminalStreamEvent> {
        let streamURL = baseURL.appendingPathComponent("v1/code/terminal/sessions/\(sessionId)/stream")
        let authToken = token
        let member = memberId
        let macId = Self.nonEmpty(selectedMacId)
        return AsyncStream { continuation in
            let task = Task {
                var req = URLRequest(url: streamURL)
                req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                req.setValue(member, forHTTPHeaderField: "X-Morph-Member")
                req.setValue(MorphLocalization.acceptLanguageHeader, forHTTPHeaderField: "Accept-Language")
                req.timeoutInterval = 600
                if let authToken {
                    req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
                }
                if let macId {
                    req.setValue(macId, forHTTPHeaderField: "x-morph-mac-id")
                }
                do {
                    let (bytes, response) = try await streamSession.bytes(for: req)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        continuation.finish()
                        return
                    }
                    let decoder = JSONDecoder()
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard trimmed.hasPrefix("data:") else { continue }
                        let raw = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        guard let data = raw.data(using: .utf8),
                              let ev = try? decoder.decode(CodeTerminalStreamEvent.self, from: data) else { continue }
                        continuation.yield(ev)
                        if ev.type == "exit" {
                            break
                        }
                    }
                } catch {
                    // Stream terminated or cancelled.
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func sendCodeTerminalInput(sessionId: String, data: String) async throws {
        struct Payload: Encodable { let data: String }
        try await postNoDecode(path: "v1/code/terminal/sessions/\(sessionId)/input", body: Payload(data: data))
    }

    public func resizeCodeTerminalSession(sessionId: String, cols: Int, rows: Int) async throws {
        struct Payload: Encodable { let cols: Int; let rows: Int }
        try await postNoDecode(path: "v1/code/terminal/sessions/\(sessionId)/resize", body: Payload(cols: cols, rows: rows))
    }

    public func closeCodeTerminalSession(sessionId: String) async throws {
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/terminal/sessions/\(sessionId)"), method: "DELETE")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
    }

    public func fetchRawData(path: String) async throws -> Data {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetURL: URL
        if let abs = URL(string: trimmed), abs.scheme == "http" || abs.scheme == "https" {
            targetURL = abs
        } else {
            let cleaned = trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
            targetURL = URL(string: cleaned, relativeTo: baseURL)?.absoluteURL ?? baseURL.appendingPathComponent(cleaned)
        }
        // An answer can show an image from any host. The token and member go only to this transport's own server.
        let req = Self.sameOrigin(targetURL, baseURL) ? makeRequest(url: targetURL, method: "GET") : URLRequest(url: targetURL)
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return data
    }

    /// Same scheme, host and port, with the scheme's default port filled in.
    static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        func origin(_ url: URL) -> String {
            let scheme = url.scheme?.lowercased() ?? ""
            let port = url.port ?? (scheme == "https" ? 443 : 80)
            return "\(scheme)://\(url.host?.lowercased() ?? ""):\(port)"
        }
        return origin(lhs) == origin(rhs)
    }

    public func refreshCodeAccountQuotas(provider: String? = nil) async throws -> CodeQuotaRefreshResponse {
        struct Payload: Encodable { let provider: String? }
        return try await postJSON(path: "v1/code/accounts/quota/refresh", body: Payload(provider: provider))
    }

    public func makeAccountLoginForwardTarget() -> CodeAccountLoginForwardTarget? {
        guard let token, !token.isEmpty else { return nil }
        return CodeAccountLoginForwardTarget(
            baseUrl: baseURL.absoluteString,
            authToken: token,
            memberId: memberId
        )
    }

    public func startCodeAccountLogin(provider: String, email: String? = nil, plan: String? = nil, proxyUrl: String? = nil, isOwnerSeat: Bool = false, forwardTo: CodeAccountLoginForwardTarget? = nil) async throws -> CodeAccountLoginSession {
        struct Payload: Encodable {
            let provider: String
            let email: String?
            let plan: String?
            let proxyUrl: String?
            let isOwnerSeat: Bool
            let forwardTo: CodeAccountLoginForwardTarget?
        }
        struct Envelope: Decodable { let session: CodeAccountLoginSession }
        let res: Envelope = try await postJSON(
            path: "v1/code/accounts/login/start",
            body: Payload(provider: provider, email: email, plan: plan, proxyUrl: proxyUrl, isOwnerSeat: isOwnerSeat, forwardTo: forwardTo)
        )
        return res.session
    }

    public func fetchCodeAccountLogin(sessionId: String) async throws -> CodeAccountLoginSession {
        struct Envelope: Decodable { let session: CodeAccountLoginSession }
        let safeId = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/accounts/login/\(safeId)"), method: "GET")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(Envelope.self, from: data).session
    }

    public func completeCodeAccountLogin(sessionId: String, code: String) async throws -> CodeAccountLoginResponse {
        struct Payload: Encodable { let code: String }
        let safeId = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        return try await postJSON(path: "v1/code/accounts/login/\(safeId)/complete", body: Payload(code: code))
    }

    public func cancelCodeAccountLogin(sessionId: String) async throws -> CodeAccountLoginSession {
        struct Empty: Encodable {}
        struct Envelope: Decodable { let session: CodeAccountLoginSession }
        let safeId = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        let res: Envelope = try await postJSON(path: "v1/code/accounts/login/\(safeId)/cancel", body: Empty())
        return res.session
    }

    public func importLocalCodeAccount(provider: String, proxyUrl: String? = nil, isOwnerSeat: Bool = false) async throws -> CodeAccountsResponse {
        struct Payload: Encodable {
            let provider: String
            let proxyUrl: String?
            let isOwnerSeat: Bool
        }
        return try await postJSON(path: "v1/code/accounts/import-local", body: Payload(provider: provider, proxyUrl: proxyUrl, isOwnerSeat: isOwnerSeat))
    }

    public func addCodeAccountKey(provider: String, email: String, apiKey: String, proxyUrl: String? = nil, isOwnerSeat: Bool = false) async throws -> CodeAccountsResponse {
        struct Payload: Encodable {
            let id: String
            let provider: String
            let email: String
            let plan: String
            let apiKey: String
            let proxyUrl: String?
            let isOwnerSeat: Bool
        }
        let slug = email
            .lowercased()
            .replacingOccurrences(of: "@", with: "-")
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_")).inverted)
            .joined()
        let id = "\(provider)-\(slug.isEmpty ? UUID().uuidString.prefix(8).lowercased() : slug)"
        return try await postJSON(
            path: "v1/code/accounts",
            body: Payload(id: id, provider: provider, email: email, plan: "api", apiKey: apiKey, proxyUrl: proxyUrl, isOwnerSeat: isOwnerSeat)
        )
    }

    public func setCodeAccountPaused(id: String, paused: Bool) async throws -> CodeAccountView {
        struct Payload: Encodable { let paused: Bool }
        struct Envelope: Decodable { let account: CodeAccountView }
        let safeId = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let res: Envelope = try await postJSON(path: "v1/code/accounts/\(safeId)/pause", body: Payload(paused: paused))
        return res.account
    }

    public func clearCodeAccountCooldown(id: String) async throws -> CodeAccountView {
        struct Empty: Encodable {}
        struct Envelope: Decodable { let account: CodeAccountView }
        let safeId = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let res: Envelope = try await postJSON(path: "v1/code/accounts/\(safeId)/clear-cooldown", body: Empty())
        return res.account
    }

    public func setCodeAccountProxy(id: String, proxyUrl: String) async throws -> CodeAccountView {
        struct Payload: Encodable { let proxyUrl: String }
        struct Envelope: Decodable { let account: CodeAccountView }
        let safeId = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let res: Envelope = try await postJSON(path: "v1/code/accounts/\(safeId)/proxy", body: Payload(proxyUrl: proxyUrl))
        return res.account
    }

    public func setCodeAccountOwnerSeat(id: String, isOwnerSeat: Bool) async throws -> CodeAccountView {
        struct Payload: Encodable { let isOwnerSeat: Bool }
        struct Envelope: Decodable { let account: CodeAccountView }
        let safeId = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let res: Envelope = try await postJSON(path: "v1/code/accounts/\(safeId)/owner-seat", body: Payload(isOwnerSeat: isOwnerSeat))
        return res.account
    }

    public func pinCodeAccount(provider: String, accountId: String) async throws -> CodeAccountsResponse {
        struct Payload: Encodable {
            let provider: String
            let accountId: String
        }
        return try await postJSON(path: "v1/code/accounts/pin", body: Payload(provider: provider, accountId: accountId))
    }

    public func deleteCodeAccount(id: String) async throws {
        let safeId = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/accounts/\(safeId)"), method: "DELETE")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
    }

    // MARK: - Production coding agent parity

    public func compactCodeThread(threadId: String) async throws -> CodeCompactThreadResponse {
        let data = try await sendData("POST", path: "v1/code/threads/\(threadId)/compact", body: EmptyBody())
        return try Self.decodeFlexible(CodeCompactThreadResponse.self, from: data, keys: ["compact"])
    }

    public func exportCodeThread(threadId: String) async throws -> CodeThreadExportResponse {
        let data = try await getData(path: "v1/code/threads/\(threadId)/export")
        return try Self.decodeFlexible(CodeThreadExportResponse.self, from: data, keys: ["export"])
    }

    public func fetchCodeMessagesPage(threadId: String, before: String?, limit: Int?) async throws -> CodeThreadMessagesResponse {
        let data = try await getData(
            path: "v1/code/threads/\(threadId)/messages",
            query: [("before", before), ("limit", limit.map { String(max($0, 1)) })],
            timeoutInterval: 15
        )
        return try JSONDecoder().decode(CodeThreadMessagesResponse.self, from: data)
    }

    public func forkCodeThread(
        threadId: String,
        upToMessageId: String?,
        createWorktree: Bool,
        branch: String?,
        baseBranch: String?
    ) async throws -> CodeForkThreadResponse {
        struct Payload: Encodable {
            /// The name older servers read, and the one newer servers may read.
            let messageId: String?
            let upToMessageId: String?
            let createWorktree: Bool?
            let branch: String?
            let baseBranch: String?
        }
        let message = Self.nonEmpty(upToMessageId)
        return try await postJSON(
            path: "v1/code/threads/\(threadId)/fork",
            body: Payload(
                messageId: message,
                upToMessageId: message,
                createWorktree: createWorktree ? true : nil,
                branch: Self.nonEmpty(branch),
                baseBranch: Self.nonEmpty(baseBranch)
            )
        )
    }

    public func createCodeSideChat(threadId: String, model: String?, effort: CodeReasoningEffort?) async throws -> CodeThread {
        struct Payload: Encodable {
            let model: String?
            let reasoningEffort: CodeReasoningEffort?
        }
        let res: CodeThreadEnvelope = try await postJSON(
            path: "v1/code/threads/\(threadId)/side",
            body: Payload(model: Self.nonEmpty(model), reasoningEffort: effort),
            timeoutInterval: 20
        )
        return res.thread
    }

    public func promoteCodeSideChat(threadId: String) async throws -> CodeForkThreadResponse {
        struct Payload: Encodable {}
        return try await postJSON(path: "v1/code/threads/\(threadId)/promote", body: Payload(), timeoutInterval: 20)
    }

    public func updateCodeThreadPinned(threadId: String, pinned: Bool) async throws -> CodeThread {
        try await patchCodeThread(threadId: threadId, body: ["pinned": pinned])
    }

    public func fetchCodeApprovalRules() async throws -> [CodeApprovalRule] {
        let data = try await getData(path: "v1/code/approval-rules")
        return try Self.decodeFlexible([CodeApprovalRule].self, from: data, keys: ["rules", "approvalRules"])
    }

    public func createCodeApprovalRule(projectId: String?, actionKind: String?, prefix: String) async throws -> CodeApprovalRule {
        struct Payload: Encodable {
            let projectId: String?
            let actionKind: String?
            let prefix: String
        }
        let data = try await sendData(
            "POST",
            path: "v1/code/approval-rules",
            body: Payload(projectId: Self.nonEmpty(projectId), actionKind: Self.nonEmpty(actionKind), prefix: prefix)
        )
        return try Self.decodeFlexible(CodeApprovalRule.self, from: data, keys: ["rule"])
    }

    public func deleteCodeApprovalRule(id: String) async throws {
        _ = try await deleteData(path: "v1/code/approval-rules/\(id)")
    }

    public func gitPush(
        projectId: String,
        threadId: String?,
        remote: String?,
        branch: String?,
        setUpstream: Bool,
        forceWithLease: Bool
    ) async throws -> CodeGitOpResponse {
        struct Payload: Encodable {
            let remote: String?
            let branch: String?
            let setUpstream: Bool
            let forceWithLease: Bool
        }
        return try await gitOp(
            projectId: projectId,
            threadId: threadId,
            op: "push",
            body: Payload(remote: Self.nonEmpty(remote), branch: Self.nonEmpty(branch), setUpstream: setUpstream, forceWithLease: forceWithLease)
        )
    }

    public func gitPull(projectId: String, threadId: String?, rebase: Bool) async throws -> CodeGitOpResponse {
        struct Payload: Encodable { let rebase: Bool }
        return try await gitOp(projectId: projectId, threadId: threadId, op: "pull", body: Payload(rebase: rebase))
    }

    public func gitFetch(projectId: String, threadId: String?) async throws -> CodeGitOpResponse {
        try await gitOp(projectId: projectId, threadId: threadId, op: "fetch", body: EmptyBody())
    }

    public func gitStash(
        projectId: String,
        threadId: String?,
        action: String,
        message: String?,
        includeUntracked: Bool
    ) async throws -> CodeGitOpResponse {
        struct Payload: Encodable {
            let action: String
            let message: String?
            let includeUntracked: Bool
        }
        return try await gitOp(
            projectId: projectId,
            threadId: threadId,
            op: "stash",
            body: Payload(action: action, message: Self.nonEmpty(message), includeUntracked: includeUntracked)
        )
    }

    public func fetchCodeGitBranchDiff(projectId: String, threadId: String?, base: String?) async throws -> CodeGitBranchDiff {
        let data = try await getData(
            path: "v1/code/projects/\(projectId)/git/branch-diff",
            query: [("threadId", threadId), ("base", base)]
        )
        return try Self.decodeFlexible(CodeGitBranchDiff.self, from: data, keys: ["branchDiff", "diff"])
    }

    public func generateCodeCommitMessage(projectId: String, threadId: String?, stagedOnly: Bool) async throws -> String {
        struct Payload: Encodable { let stagedOnly: Bool }
        let data = try await sendData(
            "POST",
            path: "v1/code/projects/\(projectId)/git/commit-message",
            query: [("threadId", threadId)],
            body: Payload(stagedOnly: stagedOnly)
        )
        return try Self.decodeFlexible(String.self, from: data, keys: ["message", "commitMessage"])
    }

    public func fetchCodeGitPR(projectId: String, threadId: String?) async throws -> CodeGitPRStatusResponse {
        let data = try await getData(path: "v1/code/projects/\(projectId)/git/pr", query: [("threadId", threadId)])
        return try JSONDecoder().decode(CodeGitPRStatusResponse.self, from: data)
    }

    public func createCodeGitPR(
        projectId: String,
        threadId: String?,
        title: String,
        body: String,
        base: String?,
        draft: Bool
    ) async throws -> CodeGitOpResponse {
        struct Payload: Encodable {
            let title: String
            let body: String
            let base: String?
            let draft: Bool
        }
        return try await gitOp(
            projectId: projectId,
            threadId: threadId,
            op: "pr/create",
            body: Payload(title: title, body: body, base: Self.nonEmpty(base), draft: draft)
        )
    }

    public func mergeCodeGitPR(
        projectId: String,
        threadId: String?,
        number: Int?,
        method: String,
        deleteBranch: Bool
    ) async throws -> CodeGitOpResponse {
        struct Payload: Encodable {
            let number: Int?
            let method: String
            let deleteBranch: Bool
        }
        return try await gitOp(
            projectId: projectId,
            threadId: threadId,
            op: "pr/merge",
            body: Payload(number: number, method: method, deleteBranch: deleteBranch)
        )
    }

    public func createCodeWorktree(
        projectId: String,
        branch: String,
        baseBranch: String?,
        threadId: String?,
        copyEnv: Bool,
        runSetup: Bool
    ) async throws -> CodeWorktreeResponse {
        struct Payload: Encodable {
            let branch: String
            let baseBranch: String?
            let threadId: String?
            let copyEnv: Bool
            let runSetup: Bool
            let createThread: Bool
        }
        return try await postJSON(
            path: "v1/code/projects/\(projectId)/git/worktree",
            body: Payload(
                branch: branch,
                baseBranch: Self.nonEmpty(baseBranch),
                threadId: Self.nonEmpty(threadId),
                copyEnv: copyEnv,
                runSetup: runSetup,
                createThread: false
            )
        )
    }

    public func removeCodeWorktree(
        projectId: String,
        worktreePath: String,
        branch: String?,
        deleteBranch: Bool,
        force: Bool
    ) async throws -> CodeGitOpResponse {
        struct Payload: Encodable {
            let worktreePath: String
            let branch: String?
            let deleteBranch: Bool
            let force: Bool
        }
        return try await gitOp(
            projectId: projectId,
            threadId: nil,
            op: "worktree/remove",
            body: Payload(worktreePath: worktreePath, branch: Self.nonEmpty(branch), deleteBranch: deleteBranch, force: force)
        )
    }

    public func applyCodeWorktree(
        projectId: String,
        threadId: String?,
        worktreePath: String,
        targetBranch: String?,
        mode: String
    ) async throws -> CodeGitOpResponse {
        struct Payload: Encodable {
            let worktreePath: String
            let targetBranch: String?
            let mode: String
        }
        return try await gitOp(
            projectId: projectId,
            threadId: threadId,
            op: "worktree/apply",
            body: Payload(worktreePath: worktreePath, targetBranch: Self.nonEmpty(targetBranch), mode: mode)
        )
    }

    public func fetchCodeWorkspaceTree(projectId: String, threadId: String?, path: String?) async throws -> CodeWorkspaceTreeResponse {
        let data = try await getData(
            path: "v1/code/projects/\(projectId)/tree",
            query: [("threadId", threadId), ("path", path)]
        )
        return try Self.decodeFlexible(CodeWorkspaceTreeResponse.self, from: data, keys: ["tree"])
    }

    public func fetchCodeSkills(projectId: String?) async throws -> [CodeSkillItem] {
        let data = try await getData(path: "v1/code/skills", query: [("projectId", projectId)])
        return try Self.decodeFlexible([CodeSkillItem].self, from: data, keys: ["skills"])
    }

    public func saveCodeSkill(name: String, description: String, content: String, projectId: String?) async throws -> CodeSkillItem {
        struct Payload: Encodable {
            let name: String
            let description: String
            let content: String
            let projectId: String?
        }
        let data = try await sendData(
            "PUT",
            path: "v1/code/skills/\(Self.pathSegment(name))",
            body: Payload(name: name, description: description, content: content, projectId: Self.nonEmpty(projectId))
        )
        return try Self.decodeFlexible(CodeSkillItem.self, from: data, keys: ["skill"])
    }

    public func deleteCodeSkill(name: String, projectId: String?) async throws {
        _ = try await deleteData(path: "v1/code/skills/\(Self.pathSegment(name))", query: [("projectId", projectId)])
    }

    public func fetchCodeHarnessConfig(projectId: String?) async throws -> CodeHarnessConfig {
        let data = try await getData(path: "v1/code/harness/config", query: [("projectId", projectId)])
        return try Self.decodeFlexible(CodeHarnessConfig.self, from: data, keys: ["config", "harness"])
    }

    /// Saves the parts of the harness that are set; a nil part stays as it is.
    public func saveCodeHarnessConfig(
        projectId: String?,
        agentsMd: String?,
        projectAgentsMd: String?,
        mcpServers: [CodeMCPServerConfig]?
    ) async throws -> CodeHarnessConfig {
        try await saveCodeHarnessConfig(
            projectId: projectId,
            agentsMd: agentsMd,
            projectAgentsMd: projectAgentsMd,
            mcpServers: mcpServers,
            hooks: nil,
            permissionRules: nil,
            autoCompactEnabled: nil,
            autoCompactTokens: nil,
            networkSandbox: nil
        )
    }

    /// Saves the parts of the harness that are set; a nil part stays as it is.
    public func saveCodeHarnessConfig(
        projectId: String?,
        agentsMd: String?,
        projectAgentsMd: String?,
        mcpServers: [CodeMCPServerConfig]?,
        hooks: [CodeHarnessHook]?,
        permissionRules: [CodeHarnessPermissionRule]?,
        autoCompactEnabled: Bool?,
        autoCompactTokens: Int?,
        networkSandbox: String?
    ) async throws -> CodeHarnessConfig {
        struct Payload: Encodable {
            let projectId: String?
            let agentsMd: String?
            let projectAgentsMd: String?
            let mcpServers: [CodeMCPServerConfig]?
            let hooks: [CodeHarnessHook]?
            let permissionRules: [CodeHarnessPermissionRule]?
            let autoCompactEnabled: Bool?
            let autoCompactTokens: Int?
            let networkSandbox: String?
        }
        let data = try await sendData(
            "PUT",
            path: "v1/code/harness/config",
            body: Payload(
                projectId: Self.nonEmpty(projectId),
                agentsMd: agentsMd,
                projectAgentsMd: projectAgentsMd,
                mcpServers: mcpServers,
                hooks: hooks,
                permissionRules: permissionRules,
                autoCompactEnabled: autoCompactEnabled,
                autoCompactTokens: autoCompactTokens,
                networkSandbox: networkSandbox
            )
        )
        return try Self.decodeFlexible(CodeHarnessConfig.self, from: data, keys: ["config", "harness"])
    }

    public func saveCodeProviderHarnesses(_ providerHarnesses: [String: String]) async throws -> CodeHarnessConfig {
        struct Payload: Encodable {
            let providerHarnesses: [String: String]
        }
        let data = try await sendData("PUT", path: "v1/code/harness/config", body: Payload(providerHarnesses: providerHarnesses))
        return try Self.decodeFlexible(CodeHarnessConfig.self, from: data, keys: ["config", "harness"])
    }

    public func saveCodeOrchestratorConfig(
        orchestratorModel: String?,
        workerDefaultModel: String?,
        workerEffort: String?,
        workerHarnesses: [String: String]?
    ) async throws -> CodeHarnessConfig {
        struct Payload: Encodable {
            let orchestratorModel: String?
            let workerDefaultModel: String?
            let workerEffort: String?
            let workerHarnesses: [String: String]?
        }
        let data = try await sendData(
            "PUT",
            path: "v1/code/harness/config",
            body: Payload(
                orchestratorModel: orchestratorModel,
                workerDefaultModel: workerDefaultModel,
                workerEffort: workerEffort,
                workerHarnesses: workerHarnesses
            )
        )
        return try Self.decodeFlexible(CodeHarnessConfig.self, from: data, keys: ["config", "harness"])
    }

    public func fetchCodeProjectScripts(projectId: String) async throws -> [CodeProjectScript] {
        let data = try await getData(path: "v1/code/projects/\(projectId)/scripts")
        return try Self.decodeFlexible([CodeProjectScript].self, from: data, keys: ["scripts"])
    }

    public func saveCodeProjectScripts(projectId: String, scripts: [CodeProjectScript]) async throws -> [CodeProjectScript] {
        struct Payload: Encodable { let scripts: [CodeProjectScript] }
        let data = try await sendData("PUT", path: "v1/code/projects/\(projectId)/scripts", body: Payload(scripts: scripts))
        return try Self.decodeFlexible([CodeProjectScript].self, from: data, keys: ["scripts"])
    }

    public func runCodeProjectScript(projectId: String, scriptId: String, threadId: String?) async throws -> CodeExecResponse {
        struct Payload: Encodable { let threadId: String? }
        return try await postJSON(
            path: "v1/code/projects/\(projectId)/scripts/\(Self.pathSegment(scriptId))/run",
            body: Payload(threadId: Self.nonEmpty(threadId))
        )
    }

    /// The morphcode daemon's version and what it can do, from its unauthenticated health endpoint.
    public func fetchCodeDaemonHealth() async throws -> CodeDaemonHealth {
        let data = try await getData(path: "health")
        return try JSONDecoder().decode(CodeDaemonHealth.self, from: data)
    }

    // MARK: - Parity v2

    public func fetchCodeGitPRDetails(projectId: String, threadId: String?, number: Int?) async throws -> CodeGitPRDetails {
        let data = try await getData(
            path: "v1/code/projects/\(projectId)/git/pr/details",
            query: [("threadId", threadId), ("number", number.map(String.init))]
        )
        return try Self.decodeFlexible(CodeGitPRDetails.self, from: data, keys: ["details"])
    }

    public func fetchCodeGitPRCILogs(
        projectId: String,
        threadId: String?,
        number: Int?,
        check: String?,
        tailLines: Int?
    ) async throws -> CodeGitCILogResponse {
        let data = try await getData(
            path: "v1/code/projects/\(projectId)/git/pr/ci-logs",
            query: [
                ("threadId", threadId),
                ("number", number.map(String.init)),
                ("check", check),
                ("tailLines", tailLines.map(String.init)),
            ]
        )
        return try JSONDecoder().decode(CodeGitCILogResponse.self, from: data)
    }

    public func replyCodeGitPR(
        projectId: String,
        threadId: String?,
        number: Int?,
        reviewThreadId: String?,
        body: String,
        resolve: Bool
    ) async throws -> CodeGitOpResponse {
        struct Payload: Encodable {
            let number: Int?
            let reviewThreadId: String?
            let body: String
            let resolve: Bool
        }
        return try await gitOp(
            projectId: projectId,
            threadId: threadId,
            op: "pr/reply",
            body: Payload(number: number, reviewThreadId: Self.nonEmpty(reviewThreadId), body: body, resolve: resolve)
        )
    }

    public func fetchCodeGitLog(projectId: String, threadId: String?, limit: Int) async throws -> [CodeGitCommitEntry] {
        let data = try await getData(
            path: "v1/code/projects/\(projectId)/git/log",
            query: [("threadId", threadId), ("limit", String(limit))]
        )
        return try Self.decodeFlexible([CodeGitCommitEntry].self, from: data, keys: ["commits", "log"])
    }

    public func fetchCodeGitCommitDiff(projectId: String, threadId: String?, sha: String) async throws -> CodeGitCommitDiff {
        let data = try await getData(
            path: "v1/code/projects/\(projectId)/git/commit-diff",
            query: [("threadId", threadId), ("sha", sha)]
        )
        return try Self.decodeFlexible(CodeGitCommitDiff.self, from: data, keys: ["commitDiff"])
    }

    public func runCodeGitReview(projectId: String, threadId: String?, scope: String, baseBranch: String?) async throws -> CodeReviewResponse {
        struct Payload: Encodable {
            let scope: String
            let baseBranch: String?
        }
        let data = try await sendData(
            "POST",
            path: "v1/code/projects/\(projectId)/git/review",
            query: [("threadId", threadId)],
            body: Payload(scope: scope, baseBranch: Self.nonEmpty(baseBranch))
        )
        return try Self.decodeFlexible(CodeReviewResponse.self, from: data, keys: ["review"])
    }

    public func fetchCodeCLISessions(provider: String, limit: Int) async throws -> [CodeCLISessionSummary] {
        let data = try await getData(path: "v1/code/cli-sessions", query: [("provider", provider), ("limit", String(limit))])
        return try Self.decodeFlexible([CodeCLISessionSummary].self, from: data, keys: ["sessions"])
    }

    public func importCodeCLISession(provider: String, sessionId: String, cwd: String, sourcePath: String?) async throws -> CodeCLISessionImportResponse {
        struct Payload: Encodable {
            let provider: String
            let sessionId: String
            let cwd: String
            let sourcePath: String?
        }
        let data = try await sendData(
            "POST",
            path: "v1/code/cli-sessions/import",
            body: Payload(provider: provider, sessionId: sessionId, cwd: cwd, sourcePath: Self.nonEmpty(sourcePath))
        )
        return try JSONDecoder().decode(CodeCLISessionImportResponse.self, from: data)
    }

    public func fetchCodeCLIHandoff(threadId: String) async throws -> CodeCLISessionHandoff {
        let data = try await getData(path: "v1/code/threads/\(threadId)/cli-handoff")
        return try Self.decodeFlexible(CodeCLISessionHandoff.self, from: data, keys: ["handoff"])
    }

    // MARK: - Wave 1A/1B T3 Code parity

    public func settleCodeThread(threadId: String, settled: Bool) async throws -> CodeThread {
        try await patchCodeThread(threadId: threadId, body: ["settled": settled])
    }

    public func snoozeCodeThread(threadId: String, until: String?) async throws -> CodeThread {
        // Dictionary encoding preserves `nil` as JSON `null` so the server clears an active snooze.
        try await patchCodeThread(threadId: threadId, body: ["snoozedUntil": until])
    }

    public func regenerateCodeThreadTitle(threadId: String) async throws -> CodeThread {
        let data = try await sendData("POST", path: "v1/code/threads/\(threadId)/regenerate-title", body: EmptyBody())
        return try Self.decodeFlexible(CodeThread.self, from: data, keys: ["thread"])
    }

    public func delegateCodeTask(
        parentThreadId: String,
        prompt: String,
        worktree: Bool = false,
        model: String? = nil,
        effort: String? = nil,
        accessMode: String? = nil
    ) async throws -> CodeThread {
        let payload = CodeDelegateRequest(
            brief: prompt,
            worktree: worktree,
            model: Self.nonEmpty(model),
            effort: Self.nonEmpty(effort),
            accessMode: Self.nonEmpty(accessMode)
        )
        let data = try await sendData("POST", path: "v1/code/threads/\(parentThreadId)/delegate", body: payload)
        if let response = try? JSONDecoder().decode(CodeDelegateResponse.self, from: data) {
            return response.thread
        }
        return try Self.decodeFlexible(CodeThread.self, from: data, keys: ["thread", "childThread"])
    }

    public func fetchCodeChildThreads(parentThreadId: String) async throws -> [CodeThread] {
        struct ChildEntry: Decodable {
            let thread: CodeThread
            let status: String?
            let latestSummary: String?
        }
        struct ChildrenEnvelope: Decodable {
            let children: [ChildEntry]
        }
        let data = try await getData(path: "v1/code/threads/\(parentThreadId)/children")
        if let wrapped = try? JSONDecoder().decode(ChildrenEnvelope.self, from: data) {
            return wrapped.children.map(\.thread)
        }
        return try Self.decodeFlexible([CodeThread].self, from: data, keys: ["children", "threads"])
    }

    public func mergeBackCodeThread(sourceThreadId: String, targetThreadId: String) async throws {
        struct Payload: Encodable { let targetThreadId: String }
        try await postNoDecode(
            path: "v1/code/threads/\(sourceThreadId)/merge-back",
            body: Payload(targetThreadId: targetThreadId)
        )
    }

    public func watchCodePR(
        threadId: String,
        url: String? = nil,
        repo: String? = nil,
        number: Int? = nil,
        until: String
    ) async throws -> CodeThread {
        struct Payload: Encodable {
            let url: String?
            let repo: String?
            let number: Int?
            let until: String
        }
        let data = try await sendData(
            "POST",
            path: "v1/code/threads/\(threadId)/watch-pr",
            body: Payload(url: Self.nonEmpty(url), repo: Self.nonEmpty(repo), number: number, until: until)
        )
        return try Self.decodeFlexible(CodeThread.self, from: data, keys: ["thread"])
    }

    public func unwatchCodePR(
        threadId: String,
        url: String? = nil,
        number: Int? = nil
    ) async throws -> CodeThread {
        struct Payload: Encodable {
            let url: String?
            let number: Int?
        }
        let targetURL = self.url(
            path: "v1/code/threads/\(threadId)/watch-pr",
            query: [("url", Self.nonEmpty(url)), ("number", number.map(String.init))]
        )
        var req = makeRequest(url: targetURL, method: "DELETE")
        if Self.nonEmpty(url) != nil || number != nil {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(Payload(url: Self.nonEmpty(url), number: number))
        }
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try Self.decodeFlexible(CodeThread.self, from: data, keys: ["thread"])
    }

    public func fetchCodePRGuide(threadId: String, generate: Bool = false) async throws -> CodePRGuide {
        let data: Data
        if generate {
            data = try await sendData("POST", path: "v1/code/threads/\(threadId)/pr-guide", body: EmptyBody())
        } else {
            data = try await getData(path: "v1/code/threads/\(threadId)/pr-guide")
        }
        return try Self.decodeFlexible(CodePRGuide.self, from: data, keys: ["guide"])
    }

    /// Streams raw SSE `data:` payloads from `/v1/code/events` on both Cloud and Local transports.
    public func streamCodeEvents() -> AsyncThrowingStream<String, Error> {
        var req = makeRequest(url: baseURL.appendingPathComponent("v1/code/events"), method: "GET")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 300
        let streamSession = streamSession
        return AsyncThrowingStream { continuation in
            let task = Task { [req] in
                do {
                    let (bytes, response) = try await streamSession.bytes(for: req)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        var body = Data()
                        for try await byte in bytes {
                            body.append(byte)
                        }
                        let serverErr = try? JSONDecoder().decode(ServerErrorEnvelope.self, from: body).error
                        continuation.finish(throwing: SyncError.httpStatus(http.statusCode, serverErr))
                        return
                    }
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard trimmed.hasPrefix("data:") else { continue }
                        let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                        if !payload.isEmpty {
                            continuation.yield(payload)
                        }
                    }
                    continuation.finish()
                } catch {
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func createOneShotCodeSchedule(
        title: String,
        prompt: String,
        projectId: String,
        threadId: String? = nil,
        runAt: String? = nil,
        afterSeconds: Int? = nil,
        timezone: String? = nil,
        model: String? = nil,
        reasoningEffort: CodeReasoningEffort? = nil,
        accessMode: CodeAccessMode? = nil
    ) async throws -> CodeSchedule {
        try await createCodeSchedule(
            CodeScheduleInput(
                title: title,
                prompt: prompt,
                projectId: projectId,
                threadId: threadId,
                timezone: timezone,
                model: model,
                reasoningEffort: reasoningEffort,
                accessMode: accessMode,
                enabled: true,
                runAt: Self.nonEmpty(runAt),
                afterSeconds: afterSeconds
            )
        )
    }

    private func gitOp<Body: Encodable>(projectId: String, threadId: String?, op: String, body: Body) async throws -> CodeGitOpResponse {
        let data = try await sendData(
            "POST",
            path: "v1/code/projects/\(projectId)/git/\(op)",
            query: [("threadId", threadId)],
            body: body
        )
        return try JSONDecoder().decode(CodeGitOpResponse.self, from: data)
    }

    // MARK: - HTTP helpers

    private struct EmptyBody: Encodable {}

    /// Images go in `images` as before. When some attachments are other files, those go in `attachments`, which
    /// servers that know them read, and `images` keeps only the images.
    static func splitAttachments(_ items: [CodeImageAttachment]?) -> (images: [CodeImageAttachment]?, attachments: [CodeImageAttachment]?) {
        guard let items else { return (nil, nil) }
        let files = items.filter { !$0.isImage }
        guard !files.isEmpty else { return (items, nil) }
        let images = items.filter(\.isImage)
        return (images.isEmpty ? nil : images, files)
    }

    /// A body or response wrapped in a key, such as `{"rules": [...]}`, or the value itself: servers differ.
    static func decodeFlexible<T: Decodable>(_ type: T.Type, from data: Data, keys: [String]) throws -> T {
        let decoder = JSONDecoder()
        if !keys.isEmpty, let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] {
            for key in keys {
                guard let value = object[key], !(value is NSNull),
                      let wrapped = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
                      let decoded = try? decoder.decode(T.self, from: wrapped) else { continue }
                return decoded
            }
        }
        return try decoder.decode(T.self, from: data)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return value
    }

    /// One path segment: a name with a slash or a question mark stays one segment.
    private static func pathSegment(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private func url(path: String, query: [(String, String?)]) -> URL {
        let base = baseURL.appendingPathComponent(path)
        let items = query.compactMap { name, value -> URLQueryItem? in
            guard let value, !value.isEmpty else { return nil }
            return URLQueryItem(name: name, value: value)
        }
        guard !items.isEmpty, var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return base }
        comps.queryItems = items
        return comps.url ?? base
    }

    /// Retries once on a stale pooled keep-alive socket drop (`URLError.networkConnectionLost`) or brief
    /// Mac relay reconnect (`502 mac_disconnected` / `mac_unreachable`) for idempotent reads and temp uploads.
    private func performRetryableData(
        for request: URLRequest,
        retryRelayDisconnect: Bool = true
    ) async throws -> (Data, URLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            if retryRelayDisconnect,
               let http = response as? HTTPURLResponse,
               http.statusCode == 502,
               let code = try? JSONDecoder().decode(ServerErrorEnvelope.self, from: data).error,
               code == "mac_disconnected" || code == "mac_unreachable" {
                try await Task.sleep(for: .milliseconds(350))
                return try await session.data(for: request)
            }
            return (data, response)
        } catch let error as URLError where error.code == .networkConnectionLost && !Task.isCancelled {
            try await Task.sleep(for: .milliseconds(250))
            return try await session.data(for: request)
        }
    }

    private func getData(path: String, query: [(String, String?)] = [], timeoutInterval: TimeInterval? = nil) async throws -> Data {
        var req = makeRequest(url: url(path: path, query: query), method: "GET")
        if let timeoutInterval {
            req.timeoutInterval = timeoutInterval
        }
        let (data, response) = try await performRetryableData(for: req)
        try validate(response, data: data)
        return data
    }

    private func sendData<Body: Encodable>(_ method: String, path: String, query: [(String, String?)] = [], body: Body) async throws -> Data {
        var req = makeRequest(url: url(path: path, query: query), method: method)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Pushes, pulls, PRs and compaction can run past URLSession's default 60 seconds.
        req.timeoutInterval = 300
        req.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return data
    }

    private func deleteData(path: String, query: [(String, String?)] = []) async throws -> Data {
        let req = makeRequest(url: url(path: path, query: query), method: "DELETE")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return data
    }

    private func makeRequest(url: URL, method: String) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(memberId, forHTTPHeaderField: "X-Morph-Member")
        req.setValue(MorphLocalization.acceptLanguageHeader, forHTTPHeaderField: "Accept-Language")
        if let token {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let macId = Self.nonEmpty(selectedMacId) {
            req.setValue(macId, forHTTPHeaderField: "x-morph-mac-id")
        }
        return req
    }

    private func postJSON<Body: Encodable, Output: Decodable>(path: String, body: Body, timeoutInterval: TimeInterval = 300) async throws -> Output {
        var req = makeRequest(url: baseURL.appendingPathComponent(path), method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Complex coding turns and long-running tool calls
        // can run longer than URLSession's default 60 seconds; interactive controls override this lower.
        req.timeoutInterval = timeoutInterval
        req.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(Output.self, from: data)
    }

    private func sendJSON<Body: Encodable, Output: Decodable>(_ method: String, path: String, body: Body) async throws -> Output {
        var req = makeRequest(url: baseURL.appendingPathComponent(path), method: method)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(Output.self, from: data)
    }

    private func postNoDecode<Body: Encodable>(path: String, body: Body, timeoutInterval: TimeInterval = 180) async throws {
        var req = makeRequest(url: baseURL.appendingPathComponent(path), method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = timeoutInterval
        req.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
    }

    private func validate(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            let serverErr = try? JSONDecoder().decode(ServerErrorEnvelope.self, from: data).error
            throw SyncError.httpStatus(http.statusCode, serverErr)
        }
    }
}

/// Coordinates local-first optimistic mutations, real-time SSE delta triggers, and server sync.
public actor SyncEngine {
    public let store: LocalStore
    /// The connection this engine syncs over. Morph Code calls that keep no local copy use it directly.
    public nonisolated let transport: MorphTransport
        /// This Mac's own Morph Code bridge, once the Mac app registers it. A phone or iPad has none.
    private var localCodeTransport: MorphTransport?

    public init(store: LocalStore, transport: MorphTransport) {
        self.store = store
        self.transport = transport
    }

    /// Registers this Mac's Morph Code bridge for Local Mac work, or removes it with nil.
    public func setLocalCodeTransport(_ bridge: MorphTransport?) {
        localCodeTransport = bridge
    }

    /// Where Morph Code work for a target goes: the cloud through this engine's connection, Local Mac through this
    /// Mac's bridge or else the server's relay to the member's Mac. Local work fails when neither is there, so it
    /// never moves to the cloud unnoticed.
    private func codeTransport(for target: CodeExecutionTarget) throws -> MorphTransport {
        switch target {
        case .local:
            return localCodeTransport ?? transport
        case .cloud:
            return transport
        }
    }

    public func createVoiceTranscriptionSession(
        _ request: VoiceTranscriptionSessionRequest
    ) async throws -> VoiceTranscriptionSession {
        try await transport.createVoiceTranscriptionSession(request)
    }

    public func fetchCustomProviders() async throws -> CustomProvidersListResponse {
        try await transport.fetchCustomProviders()
    }

    public func upsertCustomProvider(_ request: UpsertCustomProviderRequest) async throws -> UpsertCustomProviderResponse {
        try await transport.upsertCustomProvider(request)
    }

    public func deleteCustomProvider(id: String) async throws {
        try await transport.deleteCustomProvider(id: id)
    }

    public func discoverCustomProviderModels(id: String, save: Bool) async throws -> DiscoverCustomProviderModelsResponse {
        try await transport.discoverCustomProviderModels(id: id, save: save)
    }

    // MARK: - Morph Code

    public func fetchCodeState(timeoutInterval: TimeInterval? = nil) async throws -> MorphCodeStateSnapshot {
        let state = try await transport.fetchCodeState(timeoutInterval: timeoutInterval)
        try? store.cacheCodeState(state)
        try? store.indexCodeThreads(state.threads)
        return state
    }

    public func fetchCodeModels() async throws -> [CodeModelOption] {
        try await transport.fetchCodeModels()
    }

    public func createCodeProject(
        name: String,
        workspacePath: String? = nil,
        repoUrl: String? = nil,
        defaultTarget: CodeExecutionTarget = .local,
        defaultModel: String = "claude/claude-sonnet-5-5"
    ) async throws -> CodeProject {
        try await transport.createCodeProject(
            name: name,
            workspacePath: workspacePath,
            repoUrl: repoUrl,
            defaultTarget: defaultTarget,
            defaultModel: defaultModel
        )
    }

    public func deleteCodeProject(id: String) async throws {
        try await transport.deleteCodeProject(id: id)
    }

    public func createCodeThread(
        projectId: String,
        title: String,
        model: String,
        executionTarget: CodeExecutionTarget,
        accessMode: CodeAccessMode? = nil,
        reasoningEffort: CodeReasoningEffort? = nil,
        worktree: Bool = false,
        baseBranch: String? = nil,
        titleStyle: CodeTitleStyle? = nil,
        titleFormat: String? = nil
    ) async throws -> CodeThread {
        try await transport.createCodeThread(
            projectId: projectId,
            title: title,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort,
            worktree: worktree,
            baseBranch: baseBranch,
            titleStyle: titleStyle,
            titleFormat: titleFormat
        )
    }

    public func deleteCodeThread(id: String) async throws {
        try await transport.deleteCodeThread(id: id)
        try? store.removeCodeThreadFromSearch(threadId: id)
    }

    public func fetchCodeMessages(threadId: String) async throws -> CodeThreadMessagesResponse {
        let res = try await transport.fetchCodeMessages(threadId: threadId)
        try? store.cacheCodeMessages(res.messages, threadId: threadId)
        indexForSearch(res)
        return res
    }

    /// One page of a thread's conversation. Pages are indexed for search as they arrive; the latest page is cached.
    public func fetchCodeMessagesPage(threadId: String, before: String?, limit: Int? = nil) async throws -> CodeThreadMessagesResponse {
        let res = try await transport.fetchCodeMessagesPage(threadId: threadId, before: before, limit: limit)
        if before == nil, res.hasMore != true {
            try? store.cacheCodeMessages(res.messages, threadId: threadId)
        }
        indexForSearch(res)
        return res
    }

    private func indexForSearch(_ res: CodeThreadMessagesResponse) {
        try? store.indexCodeThreads([res.thread])
        try? store.indexCodeMessages(
            threadId: res.thread.id,
            projectId: res.thread.projectId,
            threadTitle: res.thread.title,
            messages: res.messages
        )
    }

    public func sendCodeMessage(
        threadId: String,
        prompt: String,
        images: [CodeImageAttachment]? = nil,
        model: String? = nil,
        executionTarget: CodeExecutionTarget? = nil,
        accessMode: CodeAccessMode? = nil,
        reasoningEffort: CodeReasoningEffort? = nil
    ) async throws -> CodeSendMessageResponse {
        try await transport.sendCodeMessage(
            threadId: threadId,
            prompt: prompt,
            images: images,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort
        )
    }

    public func uploadCodeFile(projectId: String, threadId: String?, name: String, mimeType: String, dataBase64: String) async throws -> CodeUploadResponse {
        try await transport.uploadCodeFile(projectId: projectId, threadId: threadId, name: name, mimeType: mimeType, dataBase64: dataBase64)
    }

    public func searchCodeFiles(projectId: String, threadId: String?, query: String) async throws -> [String] {
        try await transport.searchCodeFiles(projectId: projectId, threadId: threadId, query: query)
    }

    public func fetchCodeGitStatus(projectId: String, threadId: String?) async throws -> CodeGitStatus {
        try await transport.fetchCodeGitStatus(projectId: projectId, threadId: threadId)
    }

    public func createCodeWorktree(projectId: String, branch: String, baseBranch: String?, createThread: Bool, model: String?) async throws -> CodeWorktreeResponse {
        try await transport.createCodeWorktree(projectId: projectId, branch: branch, baseBranch: baseBranch, createThread: createThread, model: model)
    }

    public func checkoutCodeBranch(projectId: String, threadId: String?, branch: String) async throws -> CodeGitStatus {
        try await transport.checkoutCodeBranch(projectId: projectId, threadId: threadId, branch: branch)
    }

    public func revertCodeFile(projectId: String, threadId: String?, path: String) async throws -> CodeGitStatus {
        try await transport.revertCodeFile(projectId: projectId, threadId: threadId, path: path)
    }

    public func fetchCodeGitFileDiff(projectId: String, threadId: String?, path: String, staged: Bool = false) async throws -> CodeGitFileDiff {
        try await transport.fetchCodeGitFileDiff(projectId: projectId, threadId: threadId, path: path, staged: staged)
    }

    public func stageCodeGit(projectId: String, threadId: String?, path: String? = nil, all: Bool = false, hunkIndex: Int? = nil) async throws -> CodeGitStatus {
        try await transport.stageCodeGit(projectId: projectId, threadId: threadId, path: path, all: all, hunkIndex: hunkIndex)
    }

    public func unstageCodeGit(projectId: String, threadId: String?, path: String? = nil, all: Bool = false, hunkIndex: Int? = nil) async throws -> CodeGitStatus {
        try await transport.unstageCodeGit(projectId: projectId, threadId: threadId, path: path, all: all, hunkIndex: hunkIndex)
    }

    public func discardCodeGitHunk(projectId: String, threadId: String?, path: String, hunkIndex: Int) async throws -> CodeGitStatus {
        try await transport.discardCodeGitHunk(projectId: projectId, threadId: threadId, path: path, hunkIndex: hunkIndex)
    }

    public func commitCodeGit(projectId: String, threadId: String?, message: String) async throws -> CodeGitCommitResponse {
        try await transport.commitCodeGit(projectId: projectId, threadId: threadId, message: message)
    }

    public func answerCodeQuestion(questionId: String, action: String = "accept", answers: [String: [String]]) async throws -> CodeUserQuestion {
        try await transport.answerCodeQuestion(questionId: questionId, action: action, answers: answers)
    }

    public func forkCodeThread(threadId: String, messageId: String? = nil, title: String? = nil) async throws -> CodeForkThreadResponse {
        try await transport.forkCodeThread(threadId: threadId, messageId: messageId, title: title)
    }

    public func createCodeTerminalSession(projectId: String, threadId: String?, cols: Int = 100, rows: Int = 28) async throws -> CodeTerminalSession {
        try await transport.createCodeTerminalSession(projectId: projectId, threadId: threadId, cols: cols, rows: rows)
    }

    public nonisolated func streamCodeTerminalSession(sessionId: String) -> AsyncStream<CodeTerminalStreamEvent> {
        transport.streamCodeTerminalSession(sessionId: sessionId)
    }

    public func sendCodeTerminalInput(sessionId: String, data: String) async throws {
        try await transport.sendCodeTerminalInput(sessionId: sessionId, data: data)
    }

    public func resizeCodeTerminalSession(sessionId: String, cols: Int, rows: Int) async throws {
        try await transport.resizeCodeTerminalSession(sessionId: sessionId, cols: cols, rows: rows)
    }

    public func closeCodeTerminalSession(sessionId: String) async throws {
        try await transport.closeCodeTerminalSession(sessionId: sessionId)
    }

    public func fetchRawData(path: String) async throws -> Data {
        try await transport.fetchRawData(path: path)
    }

    public func execCodeCommand(projectId: String, threadId: String?, command: String) async throws -> CodeExecResponse {
        try await transport.execCodeCommand(projectId: projectId, threadId: threadId, command: command)
    }

    public func decideCodeApproval(id: String, decision: String) async throws -> CodeApproval {
        try await transport.decideCodeApproval(id: id, decision: decision)
    }

    public nonisolated func streamCodeThread(threadId: String) -> AsyncStream<CodeStreamEvent> {
        transport.streamCodeThread(threadId: threadId)
    }

    public func cancelCodeThread(threadId: String) async throws {
        try await transport.cancelCodeThread(threadId: threadId)
    }

    public func refreshCodeAccountQuotas(provider: String? = nil) async throws -> CodeQuotaRefreshResponse {
        try await transport.refreshCodeAccountQuotas(provider: provider)
    }

    public func startCodeAccountLogin(provider: String, email: String? = nil, plan: String? = nil, proxyUrl: String? = nil, isOwnerSeat: Bool = false, forwardTo: CodeAccountLoginForwardTarget? = nil) async throws -> CodeAccountLoginSession {
        try await transport.startCodeAccountLogin(provider: provider, email: email, plan: plan, proxyUrl: proxyUrl, isOwnerSeat: isOwnerSeat, forwardTo: forwardTo)
    }

    public func fetchCodeAccountLogin(sessionId: String) async throws -> CodeAccountLoginSession {
        try await transport.fetchCodeAccountLogin(sessionId: sessionId)
    }

    public func completeCodeAccountLogin(sessionId: String, code: String) async throws -> CodeAccountLoginResponse {
        try await transport.completeCodeAccountLogin(sessionId: sessionId, code: code)
    }

    public func cancelCodeAccountLogin(sessionId: String) async throws -> CodeAccountLoginSession {
        try await transport.cancelCodeAccountLogin(sessionId: sessionId)
    }

    public func importLocalCodeAccount(provider: String, proxyUrl: String? = nil, isOwnerSeat: Bool = false) async throws -> CodeAccountsResponse {
        try await transport.importLocalCodeAccount(provider: provider, proxyUrl: proxyUrl, isOwnerSeat: isOwnerSeat)
    }

    public func addCodeAccountKey(provider: String, email: String, apiKey: String, proxyUrl: String? = nil, isOwnerSeat: Bool = false) async throws -> CodeAccountsResponse {
        try await transport.addCodeAccountKey(provider: provider, email: email, apiKey: apiKey, proxyUrl: proxyUrl, isOwnerSeat: isOwnerSeat)
    }

    public func setCodeAccountPaused(id: String, paused: Bool) async throws -> CodeAccountView {
        try await transport.setCodeAccountPaused(id: id, paused: paused)
    }

    public func clearCodeAccountCooldown(id: String) async throws -> CodeAccountView {
        try await transport.clearCodeAccountCooldown(id: id)
    }

    public func setCodeAccountProxy(id: String, proxyUrl: String) async throws -> CodeAccountView {
        try await transport.setCodeAccountProxy(id: id, proxyUrl: proxyUrl)
    }

    public func setCodeAccountOwnerSeat(id: String, isOwnerSeat: Bool) async throws -> CodeAccountView {
        try await transport.setCodeAccountOwnerSeat(id: id, isOwnerSeat: isOwnerSeat)
    }

    public func pinCodeAccount(provider: String, accountId: String) async throws -> CodeAccountsResponse {
        try await transport.pinCodeAccount(provider: provider, accountId: accountId)
    }

    public func deleteCodeAccount(id: String) async throws {
        try await transport.deleteCodeAccount(id: id)
    }

    // MARK: - Production coding agent parity

    public func compactCodeThread(threadId: String) async throws -> CodeCompactThreadResponse {
        try await transport.compactCodeThread(threadId: threadId)
    }

    public func exportCodeThread(threadId: String) async throws -> CodeThreadExportResponse {
        try await transport.exportCodeThread(threadId: threadId)
    }

    public func forkCodeThread(
        threadId: String,
        upToMessageId: String?,
        createWorktree: Bool = false,
        branch: String? = nil,
        baseBranch: String? = nil
    ) async throws -> CodeForkThreadResponse {
        try await transport.forkCodeThread(
            threadId: threadId,
            upToMessageId: upToMessageId,
            createWorktree: createWorktree,
            branch: branch,
            baseBranch: baseBranch
        )
    }

    public func updateCodeThreadPinned(threadId: String, pinned: Bool) async throws -> CodeThread {
        let thread = try await transport.updateCodeThreadPinned(threadId: threadId, pinned: pinned)
        try? store.indexCodeThreads([thread])
        return thread
    }

    public func decideCodeApproval(
        id: String,
        decision: String,
        reason: String?,
        prefix: String? = nil,
        scope: String? = nil,
        targetAccessMode: CodeAccessMode? = nil,
        clearContext: Bool? = nil,
        target: CodeExecutionTarget = .local
    ) async throws -> CodeApproval {
        try await codeTransport(for: target).decideCodeApproval(
            id: id,
            decision: decision,
            reason: reason,
            prefix: prefix,
            scope: scope,
            targetAccessMode: targetAccessMode,
            clearContext: clearContext
        )
    }

    public func fetchCodeApprovalRules() async throws -> [CodeApprovalRule] {
        try await transport.fetchCodeApprovalRules()
    }

    public func createCodeApprovalRule(projectId: String?, actionKind: String?, prefix: String) async throws -> CodeApprovalRule {
        try await transport.createCodeApprovalRule(projectId: projectId, actionKind: actionKind, prefix: prefix)
    }

    public func deleteCodeApprovalRule(id: String) async throws {
        try await transport.deleteCodeApprovalRule(id: id)
    }

    public func gitPush(
        projectId: String,
        threadId: String?,
        remote: String? = nil,
        branch: String? = nil,
        setUpstream: Bool = false,
        forceWithLease: Bool = false
    ) async throws -> CodeGitOpResponse {
        try await transport.gitPush(
            projectId: projectId,
            threadId: threadId,
            remote: remote,
            branch: branch,
            setUpstream: setUpstream,
            forceWithLease: forceWithLease
        )
    }

    public func gitPull(projectId: String, threadId: String?, rebase: Bool = false) async throws -> CodeGitOpResponse {
        try await transport.gitPull(projectId: projectId, threadId: threadId, rebase: rebase)
    }

    public func gitFetch(projectId: String, threadId: String?) async throws -> CodeGitOpResponse {
        try await transport.gitFetch(projectId: projectId, threadId: threadId)
    }

    public func gitStash(
        projectId: String,
        threadId: String?,
        action: String,
        message: String? = nil,
        includeUntracked: Bool = false
    ) async throws -> CodeGitOpResponse {
        try await transport.gitStash(
            projectId: projectId,
            threadId: threadId,
            action: action,
            message: message,
            includeUntracked: includeUntracked
        )
    }

    public func fetchCodeGitBranchDiff(projectId: String, threadId: String?, base: String? = nil) async throws -> CodeGitBranchDiff {
        try await transport.fetchCodeGitBranchDiff(projectId: projectId, threadId: threadId, base: base)
    }

    public func generateCodeCommitMessage(projectId: String, threadId: String?, stagedOnly: Bool = true) async throws -> String {
        try await transport.generateCodeCommitMessage(projectId: projectId, threadId: threadId, stagedOnly: stagedOnly)
    }

    public func commitCodeGit(projectId: String, threadId: String?, message: String, amend: Bool) async throws -> CodeGitCommitResponse {
        try await transport.commitCodeGit(projectId: projectId, threadId: threadId, message: message, amend: amend)
    }

    public func fetchCodeGitPR(projectId: String, threadId: String?) async throws -> CodeGitPRStatusResponse {
        try await transport.fetchCodeGitPR(projectId: projectId, threadId: threadId)
    }

    public func createCodeGitPR(
        projectId: String,
        threadId: String?,
        title: String,
        body: String,
        base: String? = nil,
        draft: Bool = false
    ) async throws -> CodeGitOpResponse {
        try await transport.createCodeGitPR(projectId: projectId, threadId: threadId, title: title, body: body, base: base, draft: draft)
    }

    public func mergeCodeGitPR(
        projectId: String,
        threadId: String?,
        number: Int? = nil,
        method: String = "squash",
        deleteBranch: Bool = true
    ) async throws -> CodeGitOpResponse {
        try await transport.mergeCodeGitPR(
            projectId: projectId,
            threadId: threadId,
            number: number,
            method: method,
            deleteBranch: deleteBranch
        )
    }

    public func createCodeWorktree(
        projectId: String,
        branch: String,
        baseBranch: String?,
        threadId: String?,
        copyEnv: Bool = true,
        runSetup: Bool = true
    ) async throws -> CodeWorktreeResponse {
        try await transport.createCodeWorktree(
            projectId: projectId,
            branch: branch,
            baseBranch: baseBranch,
            threadId: threadId,
            copyEnv: copyEnv,
            runSetup: runSetup
        )
    }

    public func removeCodeWorktree(
        projectId: String,
        worktreePath: String,
        branch: String? = nil,
        deleteBranch: Bool = false,
        force: Bool = false
    ) async throws -> CodeGitOpResponse {
        try await transport.removeCodeWorktree(
            projectId: projectId,
            worktreePath: worktreePath,
            branch: branch,
            deleteBranch: deleteBranch,
            force: force
        )
    }

    public func applyCodeWorktree(
        projectId: String,
        threadId: String?,
        worktreePath: String,
        targetBranch: String? = nil,
        mode: String = "merge"
    ) async throws -> CodeGitOpResponse {
        try await transport.applyCodeWorktree(
            projectId: projectId,
            threadId: threadId,
            worktreePath: worktreePath,
            targetBranch: targetBranch,
            mode: mode
        )
    }

    public func fetchCodeWorkspaceTree(projectId: String, threadId: String?, path: String? = nil) async throws -> CodeWorkspaceTreeResponse {
        try await transport.fetchCodeWorkspaceTree(projectId: projectId, threadId: threadId, path: path)
    }

    public func fetchCodeSkills(projectId: String? = nil) async throws -> [CodeSkillItem] {
        try await transport.fetchCodeSkills(projectId: projectId)
    }

    public func saveCodeSkill(name: String, description: String, content: String, projectId: String? = nil) async throws -> CodeSkillItem {
        try await transport.saveCodeSkill(name: name, description: description, content: content, projectId: projectId)
    }

    public func deleteCodeSkill(name: String, projectId: String? = nil) async throws {
        try await transport.deleteCodeSkill(name: name, projectId: projectId)
    }

    public func fetchCodeHarnessConfig(projectId: String? = nil) async throws -> CodeHarnessConfig {
        try await transport.fetchCodeHarnessConfig(projectId: projectId)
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
        networkSandbox: String? = nil
    ) async throws -> CodeHarnessConfig {
        try await transport.saveCodeHarnessConfig(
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
    }

    public func saveCodeProviderHarnesses(_ providerHarnesses: [String: String]) async throws -> CodeHarnessConfig {
        try await transport.saveCodeProviderHarnesses(providerHarnesses)
    }

    public func saveCodeOrchestratorConfig(
        orchestratorModel: String? = nil,
        workerDefaultModel: String? = nil,
        workerEffort: String? = nil,
        workerHarnesses: [String: String]? = nil
    ) async throws -> CodeHarnessConfig {
        try await transport.saveCodeOrchestratorConfig(
            orchestratorModel: orchestratorModel,
            workerDefaultModel: workerDefaultModel,
            workerEffort: workerEffort,
            workerHarnesses: workerHarnesses
        )
    }

    public func fetchCodeProjectScripts(projectId: String) async throws -> [CodeProjectScript] {
        try await transport.fetchCodeProjectScripts(projectId: projectId)
    }

    public func saveCodeProjectScripts(projectId: String, scripts: [CodeProjectScript]) async throws -> [CodeProjectScript] {
        try await transport.saveCodeProjectScripts(projectId: projectId, scripts: scripts)
    }

    public func runCodeProjectScript(projectId: String, scriptId: String, threadId: String?) async throws -> CodeExecResponse {
        try await transport.runCodeProjectScript(projectId: projectId, scriptId: scriptId, threadId: threadId)
    }

    public func fetchCodeDaemonHealth() async throws -> CodeDaemonHealth {
        try await transport.fetchCodeDaemonHealth()
    }

    // MARK: - Parity v2

    public func fetchCodeGitPRDetails(
        projectId: String,
        threadId: String? = nil,
        number: Int? = nil,
        target: CodeExecutionTarget
    ) async throws -> CodeGitPRDetails {
        try await codeTransport(for: target).fetchCodeGitPRDetails(projectId: projectId, threadId: threadId, number: number)
    }

    public func fetchCodeGitPRCILogs(
        projectId: String,
        threadId: String? = nil,
        number: Int? = nil,
        check: String? = nil,
        tailLines: Int? = nil,
        target: CodeExecutionTarget
    ) async throws -> CodeGitCILogResponse {
        try await codeTransport(for: target).fetchCodeGitPRCILogs(
            projectId: projectId,
            threadId: threadId,
            number: number,
            check: check,
            tailLines: tailLines
        )
    }

    public func replyCodeGitPR(
        projectId: String,
        threadId: String? = nil,
        number: Int? = nil,
        reviewThreadId: String? = nil,
        body: String,
        resolve: Bool = false,
        target: CodeExecutionTarget
    ) async throws -> CodeGitOpResponse {
        try await codeTransport(for: target).replyCodeGitPR(
            projectId: projectId,
            threadId: threadId,
            number: number,
            reviewThreadId: reviewThreadId,
            body: body,
            resolve: resolve
        )
    }

    public func fetchCodeGitLog(
        projectId: String,
        threadId: String? = nil,
        limit: Int = 40,
        target: CodeExecutionTarget
    ) async throws -> [CodeGitCommitEntry] {
        try await codeTransport(for: target).fetchCodeGitLog(projectId: projectId, threadId: threadId, limit: limit)
    }

    public func fetchCodeGitCommitDiff(
        projectId: String,
        threadId: String? = nil,
        sha: String,
        target: CodeExecutionTarget
    ) async throws -> CodeGitCommitDiff {
        try await codeTransport(for: target).fetchCodeGitCommitDiff(projectId: projectId, threadId: threadId, sha: sha)
    }

    public func runCodeGitReview(
        projectId: String,
        threadId: String? = nil,
        scope: String = "working",
        baseBranch: String? = nil,
        target: CodeExecutionTarget
    ) async throws -> CodeReviewResponse {
        try await codeTransport(for: target).runCodeGitReview(projectId: projectId, threadId: threadId, scope: scope, baseBranch: baseBranch)
    }

    public func fetchCodeCLISessions(
        provider: String = "all",
        limit: Int = 40,
        target: CodeExecutionTarget
    ) async throws -> [CodeCLISessionSummary] {
        try await codeTransport(for: target).fetchCodeCLISessions(provider: provider, limit: limit)
    }

    public func importCodeCLISession(
        provider: String,
        sessionId: String,
        cwd: String,
        sourcePath: String? = nil,
        target: CodeExecutionTarget
    ) async throws -> CodeCLISessionImportResponse {
        try await codeTransport(for: target).importCodeCLISession(provider: provider, sessionId: sessionId, cwd: cwd, sourcePath: sourcePath)
    }

    public func fetchCodeCLIHandoff(threadId: String, target: CodeExecutionTarget) async throws -> CodeCLISessionHandoff {
        try await codeTransport(for: target).fetchCodeCLIHandoff(threadId: threadId)
    }

    // MARK: - Wave 1A/1B T3 Code parity

    /// Probes the Local Mac workspace with a short timeout (default 8s) so sleeping Macs never stall iOS for 60s.
    public func fetchLocalCodeState(timeoutInterval: TimeInterval = 8) async throws -> MorphCodeStateSnapshot {
        let state = try await codeTransport(for: .local).fetchCodeState(timeoutInterval: timeoutInterval)
        store.cacheMacCodeStateAsync(state)
        return state
    }

    public func settleCodeThread(
        threadId: String,
        settled: Bool,
        target: CodeExecutionTarget = .local
    ) async throws -> CodeThread {
        let thread = try await codeTransport(for: target).settleCodeThread(threadId: threadId, settled: settled)
        store.indexCodeThreadsAsync([thread])
        return thread
    }

    public func snoozeCodeThread(
        threadId: String,
        until: String?,
        target: CodeExecutionTarget = .local
    ) async throws -> CodeThread {
        let thread = try await codeTransport(for: target).snoozeCodeThread(threadId: threadId, until: until)
        store.indexCodeThreadsAsync([thread])
        return thread
    }

    public func regenerateCodeThreadTitle(
        threadId: String,
        target: CodeExecutionTarget = .local
    ) async throws -> CodeThread {
        let thread = try await codeTransport(for: target).regenerateCodeThreadTitle(threadId: threadId)
        store.indexCodeThreadsAsync([thread])
        return thread
    }

    public func delegateCodeTask(
        parentThreadId: String,
        prompt: String,
        worktree: Bool = false,
        model: String? = nil,
        effort: String? = nil,
        accessMode: String? = nil,
        target: CodeExecutionTarget = .local
    ) async throws -> CodeThread {
        let child = try await codeTransport(for: target).delegateCodeTask(
            parentThreadId: parentThreadId,
            prompt: prompt,
            worktree: worktree,
            model: model,
            effort: effort,
            accessMode: accessMode
        )
        store.indexCodeThreadsAsync([child])
        return child
    }

    public func fetchCodeChildThreads(
        parentThreadId: String,
        target: CodeExecutionTarget = .local
    ) async throws -> [CodeThread] {
        try await codeTransport(for: target).fetchCodeChildThreads(parentThreadId: parentThreadId)
    }

    public func mergeBackCodeThread(
        sourceThreadId: String,
        targetThreadId: String,
        target: CodeExecutionTarget = .local
    ) async throws {
        try await codeTransport(for: target).mergeBackCodeThread(
            sourceThreadId: sourceThreadId,
            targetThreadId: targetThreadId
        )
    }

    public func watchCodePR(
        threadId: String,
        url: String? = nil,
        repo: String? = nil,
        number: Int? = nil,
        until: String,
        target: CodeExecutionTarget = .local
    ) async throws -> CodeThread {
        try await codeTransport(for: target).watchCodePR(
            threadId: threadId,
            url: url,
            repo: repo,
            number: number,
            until: until
        )
    }

    public func unwatchCodePR(
        threadId: String,
        url: String? = nil,
        number: Int? = nil,
        target: CodeExecutionTarget = .local
    ) async throws -> CodeThread {
        try await codeTransport(for: target).unwatchCodePR(
            threadId: threadId,
            url: url,
            number: number
        )
    }

    public func fetchCodePRGuide(
        threadId: String,
        generate: Bool = false,
        target: CodeExecutionTarget = .local
    ) async throws -> CodePRGuide {
        try await codeTransport(for: target).fetchCodePRGuide(threadId: threadId, generate: generate)
    }

    public nonisolated func streamCodeEvents() -> AsyncThrowingStream<String, Error> {
        transport.streamCodeEvents()
    }

    public func streamCodeEvents(target: CodeExecutionTarget) -> AsyncThrowingStream<String, Error> {
        do {
            return try codeTransport(for: target).streamCodeEvents()
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
    }

    public func createOneShotCodeSchedule(
        title: String,
        prompt: String,
        projectId: String,
        threadId: String? = nil,
        runAt: String? = nil,
        afterSeconds: Int? = nil,
        timezone: String? = nil,
        model: String? = nil,
        reasoningEffort: CodeReasoningEffort? = nil,
        accessMode: CodeAccessMode? = nil,
        target: CodeExecutionTarget = .local
    ) async throws -> CodeSchedule {
        try await codeTransport(for: target).createOneShotCodeSchedule(
            title: title,
            prompt: prompt,
            projectId: projectId,
            threadId: threadId,
            runAt: runAt,
            afterSeconds: afterSeconds,
            timezone: timezone,
            model: model,
            reasoningEffort: reasoningEffort,
            accessMode: accessMode
        )
    }

    /// Morph Code threads and messages on this device that match the query, from the local FTS5 index.
    public nonisolated func searchCode(query: String, limit: Int = 30) throws -> [CodeSearchHit] {
        try store.searchCode(query: query, limit: limit)
    }
}
