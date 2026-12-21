import Foundation

/// Top-level app mode (Morph Code local-first macOS app).
public enum MorphAppMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case code

    public var id: String { rawValue }

    public var title: String { "Morph Code" }
    public var shortTitle: String { "Code" }
    public var systemImage: String { "chevron.left.forwardslash.chevron.right" }
}

public enum CodeExecutionTarget: String, CaseIterable, Codable, Sendable, Identifiable {
    case local
    case cloud

    public var id: String { rawValue }

    /// Defaults to local for pure local-first execution.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = raw == Self.cloud.rawValue ? .cloud : .local
    }

    public var label: String {
        switch self {
        case .local: return L("Local Mac")
        case .cloud: return L("Remote")
        }
    }

    public var detail: String {
        switch self {
        case .local: return "Local morphcode daemon on this Mac"
        case .cloud: return "Remote morphcode daemon"
        }
    }

    public var systemImage: String {
        switch self {
        case .local: return "laptopcomputer"
        case .cloud: return "server.rack"
        }
    }

    public func running(onLocalBridge: Bool) -> CodeExecutionTarget {
        onLocalBridge ? .local : .cloud
    }
}

/// How a new thread works, picked on the new-thread screen before its first request.
public enum CodeNewThreadMode: String, CaseIterable, Sendable, Identifiable {
    /// Directly in the project's local folder on this Mac.
    case local
    /// In a new isolated git worktree on a dedicated branch.
    case worktree

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .local: return L("Local folder")
        case .worktree: return L("New worktree")
        }
    }

    public var systemImage: String {
        switch self {
        case .local: return "laptopcomputer"
        case .worktree: return "arrow.triangle.branch"
        }
    }

    public var target: CodeExecutionTarget { .local }

    public static func choices(projectOnMac: Bool, isGitRepo: Bool, onGitHub: Bool = false) -> [CodeNewThreadMode] {
        isGitRepo ? [.local, .worktree] : [.local]
    }
}

/// The thread the new-thread screen makes with its first request: the folder project it goes in, nil while the
/// member has none, and how it works.
public struct CodeNewThreadDraft: Equatable, Sendable {
    public var projectId: String?
    public var mode: CodeNewThreadMode

    public init(projectId: String?, mode: CodeNewThreadMode) {
        self.projectId = projectId
        self.mode = mode
    }
}

/// Execution permission mode.
public enum CodeAccessMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case defaultPermissions = "default_permissions"
    case fullAccess = "full_access"
    case plan = "plan"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .defaultPermissions: return L("Default permissions")
        case .fullAccess: return L("Full access")
        case .plan: return L("Plan")
        }
    }

    public var shortLabel: String {
        switch self {
        case .defaultPermissions: return L("Default")
        case .fullAccess: return L("Full access")
        case .plan: return L("Plan")
        }
    }

    public var detail: String {
        switch self {
        case .defaultPermissions: return L("Run workspace reads automatically and ask before risky commands")
        case .fullAccess: return L("Run commands and tools without approval prompts")
        case .plan: return L("Read-only analysis and implementation planning")
        }
    }

    public var systemImage: String {
        switch self {
        case .defaultPermissions: return "checkmark.shield"
        case .fullAccess: return "lock.open"
        case .plan: return "list.bullet.clipboard"
        }
    }
}

/// How hard a turn's model reasons, lowest first. Which levels a model runs at comes with the server's model list.
public enum CodeReasoningEffort: String, CaseIterable, Codable, Sendable, Identifiable {
    case low
    case medium
    case high
    case xhigh
    case max

    /// The levels servers offered for every model before they listed each model's.
    public static let legacyLevels: [CodeReasoningEffort] = [.low, .medium, .high, .xhigh]

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .low: return L("Low")
        case .medium: return L("Medium")
        case .high: return L("High")
        case .xhigh: return L("Extra high")
        case .max: return L("Max")
        }
    }

    public var shortLabel: String {
        switch self {
        case .low: return L("Low")
        case .medium: return L("Med")
        case .high: return L("High")
        case .xhigh: return L("XHigh")
        case .max: return L("Max")
        }
    }

    /// The level to run at among a model's levels: this one when the model has it, else the nearest above it, so a
    /// turn never reasons less than picked, else the model's highest. A model that takes no effort leaves the level
    /// as it is, for the next model. The runner picks a level the same way.
    public func nearest(in levels: [CodeReasoningEffort]) -> CodeReasoningEffort {
        guard !levels.isEmpty, !levels.contains(self) else { return self }
        return levels.filter { $0.rank > rank }.min { $0.rank < $1.rank } ?? levels.max { $0.rank < $1.rank } ?? self
    }

    private var rank: Int {
        Self.allCases.firstIndex(of: self) ?? 0
    }
}

public struct CodeModelOption: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    public let name: String
    public let provider: String
    public let detail: String
    public let available: Bool?
    public let unavailableReason: String?
    /// The efforts the model runs at, lowest first, as the server lists them. Empty for a model that takes none; nil
    /// from servers that list none.
    public let efforts: [String]?

    public init(
        id: String,
        name: String,
        provider: String,
        detail: String,
        available: Bool? = nil,
        unavailableReason: String? = nil,
        efforts: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.provider = provider
        self.detail = detail
        self.available = available
        self.unavailableReason = unavailableReason
        self.efforts = efforts
    }

    /// The efforts the menus offer for the model, lowest first: the listed levels this app knows, or the levels every
    /// model had when the server lists none.
    public var effortLevels: [CodeReasoningEffort] {
        guard let efforts else { return CodeReasoningEffort.legacyLevels }
        return CodeReasoningEffort.allCases.filter { efforts.contains($0.rawValue) }
    }

    /// Claude and Codex support every effort level; DeepSeek supports low, high, and max.
    private static let allEfforts = CodeReasoningEffort.allCases.map(\.rawValue)

    public static var catalog: [CodeModelOption] {
        [
            CodeModelOption(id: "auto", name: L("Auto"), provider: "auto", detail: L("Automatic routing across configured engines"), efforts: allEfforts),
            CodeModelOption(id: "orchestrator", name: L("Orchestrator"), provider: "orchestrator", detail: L("Decomposes tasks and delegates to parallel workers"), efforts: allEfforts),
            CodeModelOption(id: "agy/gemini-4-neon-medium", name: "Gemini 4 Neon", provider: "antigravity", detail: L("Official agy ACP · Balanced default")),
            CodeModelOption(id: "agy/gemini-helium-high", name: "Gemini Helium", provider: "antigravity", detail: L("Standard coding · agy ACP")),
            CodeModelOption(id: "agy/gemini-3.8-flash-high", name: "Gemini 3.8 Flash", provider: "antigravity", detail: L("Ultra-fast responses · agy ACP")),
            CodeModelOption(id: "claude/claude-fable-5-2", name: "Claude Fable 5.2", provider: "claude", detail: L("Architecture and long autonomous runs"), efforts: allEfforts),
            CodeModelOption(id: "claude/claude-opus-5-5", name: "Claude Opus 5.5", provider: "claude", detail: L("Complex debugging and deep reasoning"), efforts: allEfforts),
            CodeModelOption(id: "claude/claude-sonnet-5-5", name: "Claude Sonnet 5.5", provider: "claude", detail: L("Fast everyday coding and reviews"), efforts: allEfforts),
            CodeModelOption(id: "codex/gpt-6.3-astra", name: "GPT-6.3 Astra", provider: "codex", detail: L("Deep research and multi-step coding"), efforts: allEfforts),
            CodeModelOption(id: "codex/gpt-6.2-sol", name: "GPT-6.2 Sol", provider: "codex", detail: L("Balanced coding and fast edits"), efforts: allEfforts),
            CodeModelOption(id: "deepseek/deepseek-v4.1-flash-ultrafast", name: "DeepSeek Ultrafast", provider: "deepseek", detail: L("Ultra-fast responses · Low-latency API"), efforts: ["low", "high", "max"]),
            CodeModelOption(id: "deepseek/deepseek-v4.1-flash-eco", name: "DeepSeek Eco", provider: "deepseek", detail: L("Lightweight edits via low-cost API"), efforts: ["low", "high", "max"]),
        ]
    }

    public static func displayName(for id: String, dynamic: [CodeModelOption] = []) -> String {
        if let found = dynamic.first(where: { $0.id == id }) { return found.name }
        if let found = catalog.first(where: { $0.id == id }) { return found.name }
        let stripped = id.contains("/") ? String(id.split(separator: "/").last ?? Substring(id)) : id
        return stripped
            .split(separator: "-")
            .map { seg in
                let s = String(seg)
                if s.lowercased() == "xhigh" { return "XHigh" }
                if s.lowercased() == "gpt" { return "GPT" }
                return s.prefix(1).uppercased() + s.dropFirst()
            }
            .joined(separator: " ")
    }
}

/// Token & context window consumption tracked on a Morph Code thread.
public struct CodeContextBreakdown: Codable, Sendable, Equatable {
    public let systemTokens: Int64?
    public let toolTokens: Int64?
    public let cacheTokens: Int64?
    public let conversationTokens: Int64?

    public init(
        systemTokens: Int64? = nil,
        toolTokens: Int64? = nil,
        cacheTokens: Int64? = nil,
        conversationTokens: Int64? = nil
    ) {
        self.systemTokens = systemTokens
        self.toolTokens = toolTokens
        self.cacheTokens = cacheTokens
        self.conversationTokens = conversationTokens
    }
}

public struct CodeTokenUsage: Codable, Sendable, Equatable {
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let reasoningTokens: Int64?
    public let cacheReadTokens: Int64?
    public let cacheWriteTokens: Int64?
    public let contextTokens: Int64
    public let contextWindow: Int64
    public let totalCostUsd: Double?
    public let breakdown: CodeContextBreakdown?

    public init(
        inputTokens: Int64 = 0,
        outputTokens: Int64 = 0,
        reasoningTokens: Int64? = nil,
        cacheReadTokens: Int64? = nil,
        cacheWriteTokens: Int64? = nil,
        contextTokens: Int64 = 0,
        contextWindow: Int64 = 0,
        totalCostUsd: Double? = nil,
        breakdown: CodeContextBreakdown? = nil
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.reasoningTokens = reasoningTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.contextTokens = contextTokens
        self.contextWindow = contextWindow
        self.totalCostUsd = totalCostUsd
        self.breakdown = breakdown
    }

    public var contextFraction: Double {
        guard contextWindow > 0 else { return 0 }
        return min(1.0, max(0.0, Double(contextTokens) / Double(contextWindow)))
    }
}

/// Structured context-compaction boundary metadata attached to a compaction turn block or system message.
/// UI renders only a concise divider; `summary` is internal handoff text for non-native fallback sessions.
public struct CodeCompactionMeta: Codable, Sendable, Equatable {
    public let trigger: String?
    public let native: Bool?
    public let preTokens: Int64?
    public let postTokens: Int64?
    public let summary: String?

    public init(
        trigger: String? = nil,
        native: Bool? = nil,
        preTokens: Int64? = nil,
        postTokens: Int64? = nil,
        summary: String? = nil
    ) {
        self.trigger = trigger
        self.native = native
        self.preTokens = preTokens
        self.postTokens = postTokens
        self.summary = summary
    }
}

/// A saved reusable approval allowlist rule matching a command or action prefix.
public struct CodeApprovalRule: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let memberId: String
    public let projectId: String?
    public let actionKind: String?
    public let prefix: String
    public let createdAt: String

    public init(
        id: String,
        memberId: String,
        projectId: String? = nil,
        actionKind: String? = nil,
        prefix: String,
        createdAt: String
    ) {
        self.id = id
        self.memberId = memberId
        self.projectId = projectId
        self.actionKind = actionKind
        self.prefix = prefix
        self.createdAt = createdAt
    }
}

/// A saved command attached to a project (setup, dev, test, lint, custom).
public struct CodeProjectScript: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    public var name: String
    public var command: String
    public var kind: String
    public var runOnWorktree: Bool?

    public init(
        id: String = UUID().uuidString,
        name: String,
        command: String,
        kind: String = "custom",
        runOnWorktree: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.command = command
        self.kind = kind
        self.runOnWorktree = runOnWorktree
    }
}

public struct CodeProject: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let memberId: String
    public let name: String
    /// `chats` for the project that holds the member's conversations on one host. A folder project has none.
    public let kind: String?
    public let workspacePath: String
    public let repoUrl: String?
    public let defaultTarget: CodeExecutionTarget
    public let defaultModel: String
    public let scripts: [CodeProjectScript]?
    public let createdAt: String
    public let updatedAt: String

    public init(
        id: String,
        memberId: String,
        name: String,
        kind: String? = nil,
        workspacePath: String,
        repoUrl: String? = nil,
        defaultTarget: CodeExecutionTarget = .local,
        defaultModel: String = "claude/claude-sonnet-5-5",
        scripts: [CodeProjectScript]? = nil,
        createdAt: String,
        updatedAt: String
    ) {
        self.id = id
        self.memberId = memberId
        self.name = name
        self.kind = kind
        self.workspacePath = workspacePath
        self.repoUrl = repoUrl
        self.defaultTarget = defaultTarget
        self.defaultModel = defaultModel
        self.scripts = scripts
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Whether this is the project the server keeps for conversations that belong to no folder. Morph Code no longer
    /// offers conversations, so the app hides this project and its threads.
    public var isConversations: Bool {
        kind == "chats"
    }

    /// The GitHub repository the project's folder is a clone of, as lowercase owner/name. It pairs a Mac project with
    /// the server's clone of the same repository.
    public var gitHubRepo: String? {
        guard let repoUrl, let url = URL(string: repoUrl), url.host?.lowercased() == "github.com" else { return nil }
        var path = url.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path.hasSuffix(".git") {
            path.removeLast(4)
        }
        return path.split(separator: "/").count == 2 ? path : nil
    }
}

/// A GitHub pull request linked to a Morph Code thread.
public struct CodeLinkedPR: Codable, Sendable, Identifiable, Equatable {
    public var id: String { url }
    public let number: Int
    public let repo: String?
    public let url: String
    public let title: String?
    public let state: String?
    public let checksState: String?
    public let reviewDecision: String?
    public let headSha: String?
    public let watched: Bool?
    public let watchUntil: String?

    public init(
        number: Int,
        repo: String? = nil,
        url: String,
        title: String? = nil,
        state: String? = nil,
        checksState: String? = nil,
        reviewDecision: String? = nil,
        headSha: String? = nil,
        watched: Bool? = nil,
        watchUntil: String? = nil
    ) {
        self.number = number
        self.repo = repo
        self.url = url
        self.title = title
        self.state = state
        self.checksState = checksState
        self.reviewDecision = reviewDecision
        self.headSha = headSha
        self.watched = watched
        self.watchUntil = watchUntil
    }
}

/// An issue (Linear, GitHub, Jira, etc.) linked to a Morph Code thread.
public struct CodeLinkedIssue: Codable, Sendable, Identifiable, Equatable {
    public var id: String { key }
    public let key: String
    public let title: String?
    public let url: String?
    public let provider: String?
    public let state: String?

    public init(
        key: String,
        title: String? = nil,
        url: String? = nil,
        provider: String? = nil,
        state: String? = nil
    ) {
        self.key = key
        self.title = title
        self.url = url
        self.provider = provider
        self.state = state
    }
}

/// A review guide generated for a thread's pull request.
public struct CodePRGuide: Codable, Sendable, Equatable {
    public let headSha: String?
    public let summary: String
    public let why: String?
    public let keyFiles: [String]?
    public let risks: [String]?
    public let verification: String?
    public let markdown: String?
    public let updatedAt: String?

    /// Backwards-compatible alias exposing `keyFiles` for UI call sites.
    public var highlights: [String] { keyFiles ?? [] }
    /// Backwards-compatible alias exposing `updatedAt` for UI call sites.
    public var generatedAt: String { updatedAt ?? "" }

    private enum CodingKeys: String, CodingKey {
        case headSha, summary, why, keyFiles, highlights, risks, verification, markdown, updatedAt, generatedAt
    }

    public init(
        headSha: String? = nil,
        summary: String,
        why: String? = nil,
        keyFiles: [String]? = nil,
        risks: [String]? = nil,
        verification: String? = nil,
        markdown: String? = nil,
        updatedAt: String? = nil
    ) {
        self.headSha = headSha
        self.summary = summary
        self.why = why
        self.keyFiles = keyFiles
        self.risks = risks
        self.verification = verification
        self.markdown = markdown
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.headSha = try c.decodeIfPresent(String.self, forKey: .headSha)
        self.summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        self.why = try c.decodeIfPresent(String.self, forKey: .why)
        self.keyFiles = try c.decodeIfPresent([String].self, forKey: .keyFiles)
            ?? c.decodeIfPresent([String].self, forKey: .highlights)
        self.risks = try c.decodeIfPresent([String].self, forKey: .risks)
        self.verification = try c.decodeIfPresent(String.self, forKey: .verification)
        self.markdown = try c.decodeIfPresent(String.self, forKey: .markdown)
        self.updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
            ?? c.decodeIfPresent(String.self, forKey: .generatedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(headSha, forKey: .headSha)
        try c.encode(summary, forKey: .summary)
        try c.encodeIfPresent(why, forKey: .why)
        try c.encodeIfPresent(keyFiles, forKey: .keyFiles)
        try c.encodeIfPresent(risks, forKey: .risks)
        try c.encodeIfPresent(verification, forKey: .verification)
        try c.encodeIfPresent(markdown, forKey: .markdown)
        try c.encodeIfPresent(updatedAt, forKey: .updatedAt)
    }
}

/// Request payload to delegate a sub-task to a child thread.
public struct CodeDelegateRequest: Codable, Sendable, Equatable {
    public let brief: String
    public let worktree: Bool
    public let model: String?
    public let effort: String?
    public let accessMode: String?

    public var prompt: String { brief }

    private enum CodingKeys: String, CodingKey {
        case brief, worktree, model, effort, accessMode
    }

    public init(
        brief: String,
        worktree: Bool = false,
        model: String? = nil,
        effort: String? = nil,
        accessMode: String? = nil
    ) {
        self.brief = brief
        self.worktree = worktree
        self.model = model
        self.effort = effort
        self.accessMode = accessMode
    }

    public init(
        prompt: String,
        worktree: Bool = false,
        model: String? = nil,
        effort: String? = nil,
        accessMode: String? = nil
    ) {
        self.init(brief: prompt, worktree: worktree, model: model, effort: effort, accessMode: accessMode)
    }
}

/// Response payload when a delegated child thread is created.
public struct CodeDelegateResponse: Codable, Sendable, Equatable {
    public let thread: CodeThread
    public var childThread: CodeThread { thread }

    private enum CodingKeys: String, CodingKey {
        case thread, childThread
    }

    public init(thread: CodeThread) {
        self.thread = thread
    }

    public init(childThread: CodeThread) {
        self.thread = childThread
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let thread = try c.decodeIfPresent(CodeThread.self, forKey: .thread) {
            self.thread = thread
        } else {
            self.thread = try c.decode(CodeThread.self, forKey: .childThread)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(thread, forKey: .thread)
    }
}

/// Short-lived token response allowing direct connection to the organization's broker.
public struct DirectBrokerTokenResponse: Codable, Sendable, Equatable {
    public let baseUrl: String
    public let token: String
    public let expiresAt: String

    public var url: String { baseUrl }

    private enum CodingKeys: String, CodingKey {
        case baseUrl, url, token, expiresAt
    }

    public init(baseUrl: String, token: String, expiresAt: String) {
        self.baseUrl = baseUrl
        self.token = token
        self.expiresAt = expiresAt
    }

    public init(url: String, token: String, expiresAt: String) {
        self.init(baseUrl: url, token: token, expiresAt: expiresAt)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let base = try c.decodeIfPresent(String.self, forKey: .baseUrl) {
            self.baseUrl = base
        } else {
            self.baseUrl = try c.decode(String.self, forKey: .url)
        }
        self.token = try c.decode(String.self, forKey: .token)
        self.expiresAt = try c.decode(String.self, forKey: .expiresAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(baseUrl, forKey: .baseUrl)
        try c.encode(token, forKey: .token)
        try c.encode(expiresAt, forKey: .expiresAt)
    }
}

public struct CodeThread: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let projectId: String
    public let memberId: String
    public let title: String
    public let model: String
    public let provider: String
    public let executionTarget: CodeExecutionTarget
    public let accessMode: CodeAccessMode?
    public let reasoningEffort: CodeReasoningEffort?
    public let branch: String?
    public let baseBranch: String?
    public let worktreePath: String?
    public let status: String
    public var pinned: Bool?
    public let routedAccountId: String?
    public let routedAccountLabel: String?
    public var usage: CodeTokenUsage?
    /// The scheduled task that started this thread for one of its runs.
    public let scheduleId: String?
    public var unreadCount: Int
    /// Requests sent while a turn ran, waiting to run in order once it ends.
    public let queue: [CodeQueuedPrompt]?
    /// When the member put the thread away. Nil for a thread in the list.
    public var archivedAt: String?
    /// When the thread was marked settled (done for now).
    public var settledAt: String?
    /// ISO-8601 timestamp until which the thread is snoozed.
    public var snoozedUntil: String?
    /// Parent thread id when this thread was delegated as a child task, forked from a side chat, or is a side chat.
    public let parentThreadId: String?
    /// "side" for a side chat: a read-only conversation on its parent's context that stays out of thread lists.
    public let kind: String?
    /// Pull requests linked to this thread.
    public var linkedPRs: [CodeLinkedPR]?
    /// Issues linked to this thread.
    public var linkedIssues: [CodeLinkedIssue]?
    public let createdAt: String
    public let updatedAt: String

    private enum CodingKeys: String, CodingKey {
        case id
        case projectId
        case memberId
        case title
        case model
        case provider
        case executionTarget
        case accessMode
        case reasoningEffort
        case branch
        case baseBranch
        case worktreePath
        case status
        case pinned
        case routedAccountId
        case routedAccountLabel
        case usage
        case scheduleId
        case unreadCount
        case queue
        case archivedAt
        case settledAt
        case snoozedUntil
        case parentThreadId
        case kind
        case linkedPRs = "linkedPrs"
        case linkedIssues
        case createdAt
        case updatedAt
    }

    public init(
        id: String,
        projectId: String,
        memberId: String,
        title: String,
        model: String,
        provider: String,
        executionTarget: CodeExecutionTarget,
        accessMode: CodeAccessMode? = nil,
        reasoningEffort: CodeReasoningEffort? = nil,
        branch: String? = nil,
        baseBranch: String? = nil,
        worktreePath: String? = nil,
        status: String,
        pinned: Bool? = nil,
        routedAccountId: String? = nil,
        routedAccountLabel: String? = nil,
        usage: CodeTokenUsage? = nil,
        scheduleId: String? = nil,
        unreadCount: Int = 0,
        queue: [CodeQueuedPrompt]? = nil,
        archivedAt: String? = nil,
        createdAt: String,
        updatedAt: String,
        settledAt: String? = nil,
        snoozedUntil: String? = nil,
        parentThreadId: String? = nil,
        linkedPRs: [CodeLinkedPR]? = nil,
        linkedIssues: [CodeLinkedIssue]? = nil,
        kind: String? = nil
    ) {
        self.id = id
        self.projectId = projectId
        self.memberId = memberId
        self.title = title
        self.model = model
        self.provider = provider
        self.executionTarget = executionTarget
        self.accessMode = accessMode
        self.reasoningEffort = reasoningEffort
        self.branch = branch
        self.baseBranch = baseBranch
        self.worktreePath = worktreePath
        self.status = status
        self.pinned = pinned
        self.routedAccountId = routedAccountId
        self.routedAccountLabel = routedAccountLabel
        self.usage = usage
        self.scheduleId = scheduleId
        self.unreadCount = unreadCount
        self.queue = queue
        self.archivedAt = archivedAt
        self.settledAt = settledAt
        self.snoozedUntil = snoozedUntil
        self.parentThreadId = parentThreadId
        self.kind = kind
        self.linkedPRs = linkedPRs
        self.linkedIssues = linkedIssues
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var isPinned: Bool {
        pinned == true
    }

    /// A side chat lives in its parent's side panel, never in thread lists, search or notifications.
    public var isSideChat: Bool {
        kind == "side"
    }

    public var isArchived: Bool {
        guard let archivedAt else { return false }
        return !archivedAt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var isSettled: Bool {
        guard let settledAt else { return false }
        return !settledAt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Unified archive state: treats both explicit `archivedAt` and legacy `settledAt` as archived.
    public var isEffectivelyArchived: Bool {
        isArchived || isSettled
    }

    /// Timestamp when the thread was archived or settled, for ordering the archive sheet newest-first.
    public var archiveTimestamp: String? {
        if let archivedAt, !archivedAt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return archivedAt
        }
        if let settledAt, !settledAt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return settledAt
        }
        return nil
    }

    /// Parsed snooze expiration date, using a thread-safe cached ISO-8601 formatter instead of allocating per render.
    public var snoozedUntilDate: Date? {
        guard let raw = snoozedUntil?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return Self.parseISO8601(raw)
    }

    public func isSnoozed(now: Date = Date()) -> Bool {
        guard let raw = snoozedUntil?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        if let date = Self.parseISO8601(raw) {
            return date > now
        }
        return true
    }

    public var isSnoozed: Bool {
        isSnoozed(now: Date())
    }

    /// Whether the thread belongs in the active sidebar/triage view (not archived/settled and not snoozed).
    public func isActiveForTriage(now: Date = Date()) -> Bool {
        !isEffectivelyArchived && !isSnoozed(now: now)
    }

    /// The primary linked PR: prefers an open PR, otherwise the first linked PR.
    public var primaryLinkedPR: CodeLinkedPR? {
        guard let prs = linkedPRs, !prs.isEmpty else { return nil }
        return prs.first(where: { $0.state?.lowercased() == "open" }) ?? prs.first
    }

    private final class ISO8601Cache: @unchecked Sendable {
        static let shared = ISO8601Cache()
        private let lock = NSLock()
        private let withFractional: ISO8601DateFormatter
        private let standard: ISO8601DateFormatter
        private var cache: [String: Date] = [:]

        private init() {
            let wf = ISO8601DateFormatter()
            wf.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            self.withFractional = wf
            let st = ISO8601DateFormatter()
            st.formatOptions = [.withInternetDateTime]
            self.standard = st
        }

        func parse(_ value: String) -> Date? {
            lock.lock()
            defer { lock.unlock() }
            if let hit = cache[value] { return hit }
            let parsed = withFractional.date(from: value) ?? standard.date(from: value)
            if let parsed {
                if cache.count >= 512 {
                    cache.removeAll(keepingCapacity: true)
                }
                cache[value] = parsed
            }
            return parsed
        }
    }

    private static func parseISO8601(_ value: String) -> Date? {
        ISO8601Cache.shared.parse(value)
    }

    /// The order of a thread list, newest first. Threads updated in the same second, such as two started together,
    /// keep one order by id: their servers list them in no fixed order, and the sidebar swapped them on each refresh.
    public static func newestFirst(_ a: CodeThread, _ b: CodeThread) -> Bool {
        a.updatedAt == b.updatedAt ? a.id > b.id : a.updatedAt > b.updatedAt
    }
}

/// A request waiting on a thread's running turn. The settings it was sent with stay on the server.
public struct CodeQueuedPrompt: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let prompt: String
    public let images: [CodeQueuedImage]?
    public let createdAt: String

    public init(id: String, prompt: String, images: [CodeQueuedImage]? = nil, createdAt: String) {
        self.id = id
        self.prompt = prompt
        self.images = images
        self.createdAt = createdAt
    }

    /// The request on one line, as the queue row shows it: every run of spaces and line breaks becomes one space.
    public var previewLine: String {
        prompt.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// An image sent with a queued request, read only for its name.
public struct CodeQueuedImage: Codable, Sendable, Equatable {
    public let name: String?
}

/// How a new thread is named from its first request. The server makes the title; `request` keeps the request's
/// opening words.
public enum CodeTitleStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case summary
    case bracket
    case custom
    case request

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .summary: return L("Summary")
        case .bracket: return L("[Tag] Summary")
        case .custom: return L("Custom")
        case .request: return L("First Message")
        }
    }

    /// What a title in this style looks like, for the settings row.
    public var example: String {
        switch self {
        case .summary: return L("e.g. Fix OAuth callback race condition")
        case .bracket: return L("e.g. [Billing] Add webhook retries")
        case .custom: return L("Follows your custom format pattern")
        case .request: return L("Uses the opening words of the first prompt")
        }
    }
}

/// What a request sent while a turn runs does, as in Codex: steer adds it to the running turn, queue runs it
/// once the turn ends.
public enum CodeFollowUpMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case steer
    case queue

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .steer: return L("Steer")
        case .queue: return L("Queue")
        }
    }

    /// The other mode, for the key that sends one request the other way.
    public var alternate: CodeFollowUpMode {
        switch self {
        case .steer: return .queue
        case .queue: return .steer
        }
    }
}

public struct CodeImageAttachment: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let path: String?
    public let name: String
    public let mimeType: String
    public let sizeBytes: Int64?
    public let dataBase64: String?
    public let url: String?

    public init(
        id: String = UUID().uuidString,
        path: String? = nil,
        name: String,
        mimeType: String = "image/png",
        sizeBytes: Int64? = nil,
        dataBase64: String? = nil,
        url: String? = nil
    ) {
        self.id = id
        self.path = path
        self.name = name
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.dataBase64 = dataBase64
        self.url = url
    }

    public var isImage: Bool {
        mimeType.lowercased().hasPrefix("image/")
    }
}

public struct CodeTurnBlock: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let kind: String // text, thinking, tool_call, terminal, image, artifact, browser_live_view, local_approval; diff in older replies
    public let title: String?
    public var content: String?
    public var status: String?
    public let toolName: String?
    public let toolCallId: String?
    public let parentToolCallId: String?
    /// The step's category: read, search, edit, execute, web, browser, agent or other. Steps stored earlier have none.
    public let toolKind: String?
    public let subagentRole: String?
    public let subagentStatus: String?
    public let subagentSummary: String?
    /// Optional provider identifier for a tool step (e.g. `github`, `linear`, or an MCP server name).
    public let toolProvider: String?
    public let command: String?
    public let stdout: String?
    public let stderr: String?
    public let exitCode: Int?
    public let diff: String?
    public let artifactId: String?
    public let artifactKind: String?
    public let mimeType: String?
    public let filePath: String?
    public let imageUrl: String?
    public let liveViewUrl: String?
    public let browserProfile: String?
    public let approvalId: String?
    public let actionKind: String?
    public let allowThreadAllowed: Bool?
    public let questionId: String?
    public let questions: [CodeQuestionItem]?
    public let questionAnswers: [String: [String]]?
    /// The pictures and files that came with a message the member sent into the turn.
    public let images: [CodeTurnBlock]?
    /// Inline HTML preview payload (`kind == "html_preview"`).
    public let html: String?
    public let previewTitle: String?
    public let previewHeight: Int?
    /// Interactive secret prompt fields (`kind == "secret_request"`).
    public let secretLabel: String?
    public let secretReason: String?
    /// Structured compaction boundary metadata (`kind == "compaction"`).
    public let compaction: CodeCompactionMeta?

    public init(
        id: String,
        kind: String,
        title: String? = nil,
        content: String? = nil,
        status: String? = nil,
        toolName: String? = nil,
        toolCallId: String? = nil,
        parentToolCallId: String? = nil,
        toolKind: String? = nil,
        subagentRole: String? = nil,
        subagentStatus: String? = nil,
        subagentSummary: String? = nil,
        toolProvider: String? = nil,
        command: String? = nil,
        stdout: String? = nil,
        stderr: String? = nil,
        exitCode: Int? = nil,
        diff: String? = nil,
        artifactId: String? = nil,
        artifactKind: String? = nil,
        mimeType: String? = nil,
        filePath: String? = nil,
        imageUrl: String? = nil,
        liveViewUrl: String? = nil,
        browserProfile: String? = nil,
        approvalId: String? = nil,
        actionKind: String? = nil,
        allowThreadAllowed: Bool? = nil,
        questionId: String? = nil,
        questions: [CodeQuestionItem]? = nil,
        questionAnswers: [String: [String]]? = nil,
        images: [CodeTurnBlock]? = nil,
        html: String? = nil,
        previewTitle: String? = nil,
        previewHeight: Int? = nil,
        secretLabel: String? = nil,
        secretReason: String? = nil,
        compaction: CodeCompactionMeta? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.content = content
        self.status = status
        self.toolName = toolName
        self.toolCallId = toolCallId
        self.parentToolCallId = parentToolCallId
        self.toolKind = toolKind
        self.subagentRole = subagentRole
        self.subagentStatus = subagentStatus
        self.subagentSummary = subagentSummary
        self.toolProvider = toolProvider
        self.command = command
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
        self.diff = diff
        self.artifactId = artifactId
        self.artifactKind = artifactKind
        self.mimeType = mimeType
        self.filePath = filePath
        self.imageUrl = imageUrl
        self.liveViewUrl = liveViewUrl
        self.browserProfile = browserProfile
        self.approvalId = approvalId
        self.actionKind = actionKind
        self.allowThreadAllowed = allowThreadAllowed
        self.questionId = questionId
        self.questions = questions
        self.questionAnswers = questionAnswers
        self.images = images
        self.html = html
        self.previewTitle = previewTitle
        self.previewHeight = previewHeight
        self.secretLabel = secretLabel
        self.secretReason = secretReason
        self.compaction = compaction
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, title, content, status, toolName, toolCallId, parentToolCallId
        case toolKind, subagentRole, subagentStatus, subagentSummary, toolProvider
        case command, stdout, stderr, exitCode, diff
        case artifactId, artifactKind, mimeType, filePath, imageUrl, liveViewUrl, browserProfile
        case approvalId, actionKind, allowThreadAllowed
        case questionId, questions, questionAnswers, images
        case html, previewTitle, previewHeight, height
        case secretLabel, secretReason, compaction
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.kind = try c.decode(String.self, forKey: .kind)
        self.title = try c.decodeIfPresent(String.self, forKey: .title)
        self.content = try c.decodeIfPresent(String.self, forKey: .content)
        self.status = try c.decodeIfPresent(String.self, forKey: .status)
        self.toolName = try c.decodeIfPresent(String.self, forKey: .toolName)
        self.toolCallId = try c.decodeIfPresent(String.self, forKey: .toolCallId)
        self.parentToolCallId = try c.decodeIfPresent(String.self, forKey: .parentToolCallId)
        self.toolKind = try c.decodeIfPresent(String.self, forKey: .toolKind)
        self.subagentRole = try c.decodeIfPresent(String.self, forKey: .subagentRole)
        self.subagentStatus = try c.decodeIfPresent(String.self, forKey: .subagentStatus)
        self.subagentSummary = try c.decodeIfPresent(String.self, forKey: .subagentSummary)
        self.toolProvider = try c.decodeIfPresent(String.self, forKey: .toolProvider)
        self.command = try c.decodeIfPresent(String.self, forKey: .command)
        self.stdout = try c.decodeIfPresent(String.self, forKey: .stdout)
        self.stderr = try c.decodeIfPresent(String.self, forKey: .stderr)
        self.exitCode = try c.decodeIfPresent(Int.self, forKey: .exitCode)
        self.diff = try c.decodeIfPresent(String.self, forKey: .diff)
        self.artifactId = try c.decodeIfPresent(String.self, forKey: .artifactId)
        self.artifactKind = try c.decodeIfPresent(String.self, forKey: .artifactKind)
        self.mimeType = try c.decodeIfPresent(String.self, forKey: .mimeType)
        self.filePath = try c.decodeIfPresent(String.self, forKey: .filePath)
        self.imageUrl = try c.decodeIfPresent(String.self, forKey: .imageUrl)
        self.liveViewUrl = try c.decodeIfPresent(String.self, forKey: .liveViewUrl)
        self.browserProfile = try c.decodeIfPresent(String.self, forKey: .browserProfile)
        self.approvalId = try c.decodeIfPresent(String.self, forKey: .approvalId)
        self.actionKind = try c.decodeIfPresent(String.self, forKey: .actionKind)
        self.allowThreadAllowed = try c.decodeIfPresent(Bool.self, forKey: .allowThreadAllowed)
        self.questionId = try c.decodeIfPresent(String.self, forKey: .questionId)
        self.questions = try c.decodeIfPresent([CodeQuestionItem].self, forKey: .questions)
        self.questionAnswers = try c.decodeIfPresent([String: [String]].self, forKey: .questionAnswers)
        self.images = try c.decodeIfPresent([CodeTurnBlock].self, forKey: .images)
        self.html = try c.decodeIfPresent(String.self, forKey: .html)
        let explicitPreviewTitle = try c.decodeIfPresent(String.self, forKey: .previewTitle)
        self.previewTitle = explicitPreviewTitle ?? (self.kind == "html_preview" ? self.title : nil)
        self.previewHeight = try c.decodeIfPresent(Int.self, forKey: .previewHeight)
            ?? c.decodeIfPresent(Int.self, forKey: .height)
        self.secretLabel = try c.decodeIfPresent(String.self, forKey: .secretLabel)
        self.secretReason = try c.decodeIfPresent(String.self, forKey: .secretReason)
        self.compaction = try c.decodeIfPresent(CodeCompactionMeta.self, forKey: .compaction)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(content, forKey: .content)
        try c.encodeIfPresent(status, forKey: .status)
        try c.encodeIfPresent(toolName, forKey: .toolName)
        try c.encodeIfPresent(toolCallId, forKey: .toolCallId)
        try c.encodeIfPresent(parentToolCallId, forKey: .parentToolCallId)
        try c.encodeIfPresent(toolKind, forKey: .toolKind)
        try c.encodeIfPresent(subagentRole, forKey: .subagentRole)
        try c.encodeIfPresent(subagentStatus, forKey: .subagentStatus)
        try c.encodeIfPresent(subagentSummary, forKey: .subagentSummary)
        try c.encodeIfPresent(toolProvider, forKey: .toolProvider)
        try c.encodeIfPresent(command, forKey: .command)
        try c.encodeIfPresent(stdout, forKey: .stdout)
        try c.encodeIfPresent(stderr, forKey: .stderr)
        try c.encodeIfPresent(exitCode, forKey: .exitCode)
        try c.encodeIfPresent(diff, forKey: .diff)
        try c.encodeIfPresent(artifactId, forKey: .artifactId)
        try c.encodeIfPresent(artifactKind, forKey: .artifactKind)
        try c.encodeIfPresent(mimeType, forKey: .mimeType)
        try c.encodeIfPresent(filePath, forKey: .filePath)
        try c.encodeIfPresent(imageUrl, forKey: .imageUrl)
        try c.encodeIfPresent(liveViewUrl, forKey: .liveViewUrl)
        try c.encodeIfPresent(browserProfile, forKey: .browserProfile)
        try c.encodeIfPresent(approvalId, forKey: .approvalId)
        try c.encodeIfPresent(actionKind, forKey: .actionKind)
        try c.encodeIfPresent(allowThreadAllowed, forKey: .allowThreadAllowed)
        try c.encodeIfPresent(questionId, forKey: .questionId)
        try c.encodeIfPresent(questions, forKey: .questions)
        try c.encodeIfPresent(questionAnswers, forKey: .questionAnswers)
        try c.encodeIfPresent(images, forKey: .images)
        try c.encodeIfPresent(html, forKey: .html)
        try c.encodeIfPresent(previewTitle, forKey: .previewTitle)
        try c.encodeIfPresent(previewHeight, forKey: .previewHeight)
        try c.encodeIfPresent(secretLabel, forKey: .secretLabel)
        try c.encodeIfPresent(secretReason, forKey: .secretReason)
        try c.encodeIfPresent(compaction, forKey: .compaction)
    }
}

public struct CodeMessage: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let threadId: String
    public let role: String
    public let content: String
    public var blocks: [CodeTurnBlock]?
    public let model: String?
    public let provider: String?
    public let routedAccount: String?
    public let executionTarget: CodeExecutionTarget?
    public let accessMode: CodeAccessMode?
    public let reasoningEffort: CodeReasoningEffort?
    /// The scheduled task that posted this request instead of the member.
    public let scheduleId: String?
    /// The record of the workspace's files before and after the turn or revert that wrote this message, which
    /// a revert puts back.
    public let checkpointId: String?
    /// The files that turn or revert changed.
    public let fileChanges: [CodeGitFileChange]?
    /// The message whose changes this note put back.
    public let revertOf: String?
    /// Marks a system message as a context compaction divider instead of a revert note.
    public let compaction: CodeCompactionMeta?
    public let createdAt: String

    /// Whether this message represents a context compaction boundary (either structured metadata
    /// or legacy `[대화 요약]` / `대화 컨텍스트를 압축했습니다.` system notes).
    public var isCompactionMarker: Bool {
        if compaction != nil { return true }
        guard role == "system" else { return false }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("[대화 요약]")
            || trimmed.hasPrefix("[Conversation Summary]")
            || trimmed == "대화 컨텍스트를 압축했습니다."
            || trimmed == "Conversation context has been compacted."
            || trimmed == "컨텍스트 압축됨"
            || trimmed == "Context compacted"
    }

    public init(
        id: String,
        threadId: String,
        role: String,
        content: String,
        blocks: [CodeTurnBlock]? = nil,
        model: String? = nil,
        provider: String? = nil,
        routedAccount: String? = nil,
        executionTarget: CodeExecutionTarget? = nil,
        accessMode: CodeAccessMode? = nil,
        reasoningEffort: CodeReasoningEffort? = nil,
        scheduleId: String? = nil,
        checkpointId: String? = nil,
        fileChanges: [CodeGitFileChange]? = nil,
        revertOf: String? = nil,
        compaction: CodeCompactionMeta? = nil,
        createdAt: String
    ) {
        self.id = id
        self.threadId = threadId
        self.role = role
        self.content = content
        self.blocks = blocks
        self.model = model
        self.provider = provider
        self.routedAccount = routedAccount
        self.executionTarget = executionTarget
        self.accessMode = accessMode
        self.reasoningEffort = reasoningEffort
        self.scheduleId = scheduleId
        self.checkpointId = checkpointId
        self.fileChanges = fileChanges
        self.revertOf = revertOf
        self.compaction = compaction
        self.createdAt = createdAt
    }
}

public struct CodeApproval: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let threadId: String
    public let projectId: String
    public let memberId: String
    public let target: CodeExecutionTarget
    public let actionKind: String
    public let title: String
    public let summary: String
    public let payload: String
    public let commandPreview: String?
    public let diffPreview: String?
    public let planContent: String?
    public let commandPrefix: String?
    public let allowThreadAllowed: Bool
    public let allowPrefixAllowed: Bool?
    public var status: String
    public let decisionReason: String?
    public let targetAccessMode: CodeAccessMode?
    public let clearContext: Bool?
    public let decidedBy: String?
    public let decidedAt: String?
    public let createdAt: String

    public init(
        id: String,
        threadId: String,
        projectId: String,
        memberId: String,
        target: CodeExecutionTarget,
        actionKind: String,
        title: String,
        summary: String,
        payload: String,
        allowThreadAllowed: Bool,
        status: String,
        decidedBy: String? = nil,
        decidedAt: String? = nil,
        createdAt: String,
        commandPreview: String? = nil,
        diffPreview: String? = nil,
        planContent: String? = nil,
        commandPrefix: String? = nil,
        allowPrefixAllowed: Bool? = nil,
        decisionReason: String? = nil,
        targetAccessMode: CodeAccessMode? = nil,
        clearContext: Bool? = nil
    ) {
        self.id = id
        self.threadId = threadId
        self.projectId = projectId
        self.memberId = memberId
        self.target = target
        self.actionKind = actionKind
        self.title = title
        self.summary = summary
        self.payload = payload
        self.commandPreview = commandPreview
        self.diffPreview = diffPreview
        self.planContent = planContent
        self.commandPrefix = commandPrefix
        self.allowThreadAllowed = allowThreadAllowed
        self.allowPrefixAllowed = allowPrefixAllowed
        self.status = status
        self.decisionReason = decisionReason
        self.targetAccessMode = targetAccessMode
        self.clearContext = clearContext
        self.decidedBy = decidedBy
        self.decidedAt = decidedAt
        self.createdAt = createdAt
    }
}

public struct CodeQuestionOption: Codable, Sendable, Identifiable, Equatable, Hashable {
    public var id: String { value }
    public let value: String
    public let label: String
    public let description: String?

    public init(value: String, label: String, description: String? = nil) {
        self.value = value
        self.label = label
        self.description = description
    }
}

public struct CodeQuestionItem: Codable, Sendable, Identifiable, Equatable, Hashable {
    public let id: String
    public let header: String?
    public let question: String
    public let options: [CodeQuestionOption]?
    public let multiSelect: Bool?
    public let allowOther: Bool?
    public let isSecret: Bool?
    public let envKey: String?
    public let cliPreset: String?
    public let saveToProject: Bool?

    public init(
        id: String,
        header: String? = nil,
        question: String,
        options: [CodeQuestionOption]? = nil,
        multiSelect: Bool? = nil,
        allowOther: Bool? = nil,
        isSecret: Bool? = nil,
        envKey: String? = nil,
        cliPreset: String? = nil,
        saveToProject: Bool? = nil
    ) {
        self.id = id
        self.header = header
        self.question = question
        self.options = options
        self.multiSelect = multiSelect
        self.allowOther = allowOther
        self.isSecret = isSecret
        self.envKey = envKey
        self.cliPreset = cliPreset
        self.saveToProject = saveToProject
    }
}

public struct CodeUserQuestion: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let threadId: String
    public let projectId: String
    public let memberId: String
    public let title: String?
    public let message: String?
    public let questions: [CodeQuestionItem]
    public var status: String
    public var answers: [String: [String]]?
    public let createdAt: String
    public let answeredAt: String?
}

public struct CodeArtifact: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let projectId: String
    public let threadId: String
    public let memberId: String
    public let name: String
    public let kind: String
    public let mimeType: String
    public let sizeBytes: Int64
    public let filePath: String
    public let contentUrl: String?
    public let previewText: String?
    public let createdAt: String
}

public struct CodePluginConnection: Codable, Sendable, Identifiable, Equatable {
    public var id: String { provider }
    public let provider: String
    public let label: String
    public let connected: Bool
    public let accountLabel: String?
    public let scopes: [String]?
    public let mcpInjected: Bool
    public let updatedAt: String?
}

public struct CodeAccountView: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let provider: String
    public let email: String
    public let avatarUrl: String?
    public let plan: String
    public let proxyLabel: String?
    public let quota5hPct: Double
    public let quota7dPct: Double
    public let reset5hAt: String?
    public let reset7dAt: String?
    public let quotaUpdatedAt: String?
    public let estimatedTokens: Int64
    public let isOwnerSeat: Bool
    public let ownerMemberId: String?
    public let paused: Bool
    public let pinned: Bool?
    public let healthy: Bool
    public let needsReauth: Bool?
    public let proxyDuplicate: Bool?
    public let cooldownUntil: String?
    public let lastError: String?
    /// Optional external source identifier when an account was imported from a local CLI.
    public let syncSource: String?

    public init(
        id: String,
        provider: String,
        email: String,
        avatarUrl: String? = nil,
        plan: String,
        proxyLabel: String? = nil,
        quota5hPct: Double = 0,
        quota7dPct: Double = 0,
        reset5hAt: String? = nil,
        reset7dAt: String? = nil,
        quotaUpdatedAt: String? = nil,
        estimatedTokens: Int64 = 0,
        isOwnerSeat: Bool = false,
        ownerMemberId: String? = nil,
        paused: Bool = false,
        pinned: Bool? = nil,
        healthy: Bool = true,
        needsReauth: Bool? = nil,
        proxyDuplicate: Bool? = nil,
        cooldownUntil: String? = nil,
        lastError: String? = nil,
        syncSource: String? = nil
    ) {
        self.id = id
        self.provider = provider
        self.email = email
        self.avatarUrl = avatarUrl
        self.plan = plan
        self.proxyLabel = proxyLabel
        self.quota5hPct = quota5hPct
        self.quota7dPct = quota7dPct
        self.reset5hAt = reset5hAt
        self.reset7dAt = reset7dAt
        self.quotaUpdatedAt = quotaUpdatedAt
        self.estimatedTokens = estimatedTokens
        self.isOwnerSeat = isOwnerSeat
        self.ownerMemberId = ownerMemberId
        self.paused = paused
        self.pinned = pinned
        self.healthy = healthy
        self.needsReauth = needsReauth
        self.proxyDuplicate = proxyDuplicate
        self.cooldownUntil = cooldownUntil
        self.lastError = lastError
        self.syncSource = syncSource
    }
}

/// Which morphcode account pool an account management operation targets.
public enum CodeAccountPoolScope: String, CaseIterable, Identifiable, Hashable, Sendable {
    case cloud
    case local

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .cloud: return L("Shared Cloud")
        case .local: return L("This Mac (Local)")
        }
    }
}

public struct CodeAccountLoginForwardTarget: Codable, Sendable, Equatable {
    public let baseUrl: String
    public let authToken: String
    public let memberId: String

    public init(baseUrl: String, authToken: String, memberId: String) {
        self.baseUrl = baseUrl
        self.authToken = authToken
        self.memberId = memberId
    }
}

public struct CodeAccountLoginSession: Codable, Sendable, Identifiable, Equatable {
    public var id: String { sessionId }
    public let sessionId: String
    public let provider: String
    public let mode: String
    public let status: String
    public let authUrl: String?
    public let verificationUrl: String?
    public let userCode: String?
    public let needsCodePaste: Bool
    public let instructions: String?
    public let account: CodeAccountView?
    public let error: String?
    public let createdAt: String?
}

public struct CodeAccountLoginResponse: Codable, Sendable, Equatable {
    public let session: CodeAccountLoginSession
    public let account: CodeAccountView?
    public let accounts: [CodeAccountView]?
}

public struct CodeAccountsResponse: Codable, Sendable, Equatable {
    public let accounts: [CodeAccountView]
    public let pins: [String: String]?
}

public struct CodeQuotaRefreshResult: Codable, Sendable, Equatable {
    public let accountId: String
    public let provider: String
    public let ok: Bool
    public let quota5hPct: Double?
    public let quota7dPct: Double?
    public let error: String?
}

public struct CodeQuotaRefreshResponse: Codable, Sendable, Equatable {
    public let results: [CodeQuotaRefreshResult]
    public let accounts: [CodeAccountView]
}

public struct MorphCodeStateSnapshot: Codable, Sendable, Equatable {
    public let memberId: String
    public let memberOsUser: String?
    public let hostRuntime: String?
    public let daemonVersion: String?
    public let projects: [CodeProject]
    public let threads: [CodeThread]
    public let approvals: [CodeApproval]
    public let questions: [CodeUserQuestion]?
    public let approvalRules: [CodeApprovalRule]?
    public let artifacts: [CodeArtifact]
    public let plugins: [CodePluginConnection]
    public let accounts: [CodeAccountView]
    public let availableModels: [CodeModelOption]?
    public let schedules: [CodeSchedule]?

    public init(
        memberId: String = "local",
        memberOsUser: String? = nil,
        hostRuntime: String? = nil,
        daemonVersion: String? = nil,
        projects: [CodeProject],
        threads: [CodeThread],
        approvals: [CodeApproval],
        questions: [CodeUserQuestion]? = nil,
        approvalRules: [CodeApprovalRule]? = nil,
        artifacts: [CodeArtifact],
        plugins: [CodePluginConnection] = [],
        accounts: [CodeAccountView] = [],
        availableModels: [CodeModelOption]? = nil,
        schedules: [CodeSchedule]? = nil
    ) {
        self.memberId = memberId
        self.memberOsUser = memberOsUser
        self.hostRuntime = hostRuntime
        self.daemonVersion = daemonVersion
        self.projects = projects
        self.threads = threads
        self.approvals = approvals
        self.questions = questions
        self.approvalRules = approvalRules
        self.artifacts = artifacts
        self.plugins = plugins
        self.accounts = accounts
        self.availableModels = availableModels
        self.schedules = schedules
    }

    /// The workspace with a thread as its server sent it last: in its place, or first when it is new.
    public func replacingThread(_ thread: CodeThread) -> MorphCodeStateSnapshot {
        var threads = self.threads
        if let index = threads.firstIndex(where: { $0.id == thread.id }) {
            threads[index] = thread
        } else {
            threads.insert(thread, at: 0)
        }
        return changing(threads: threads)
    }

    /// The workspace with a project as its server sent it last: in its place, or first when it is new.
    public func replacingProject(_ project: CodeProject) -> MorphCodeStateSnapshot {
        var projects = self.projects
        if let index = projects.firstIndex(where: { $0.id == project.id }) {
            projects[index] = project
        } else {
            projects.insert(project, at: 0)
        }
        return changing(projects: projects)
    }

    /// The workspace once a thread is deleted: its approvals, questions and the tasks that run in it go with it,
    /// as on its server.
    public func removingThread(_ id: String) -> MorphCodeStateSnapshot {
        changing(
            threads: threads.filter { $0.id != id },
            approvals: approvals.filter { $0.threadId != id },
            questions: questions?.filter { $0.threadId != id },
            schedules: schedules?.filter { $0.threadId != id }
        )
    }

    /// The workspace once a project is deleted: its threads, approvals, questions, files and tasks go with it,
    /// as on its server.
    public func removingProject(_ id: String) -> MorphCodeStateSnapshot {
        changing(
            projects: projects.filter { $0.id != id },
            threads: threads.filter { $0.projectId != id },
            approvals: approvals.filter { $0.projectId != id },
            questions: questions?.filter { $0.projectId != id },
            artifacts: artifacts.filter { $0.projectId != id },
            schedules: schedules?.filter { $0.projectId != id }
        )
    }

    private func changing(
        projects: [CodeProject]? = nil,
        threads: [CodeThread]? = nil,
        approvals: [CodeApproval]? = nil,
        questions: [CodeUserQuestion]? = nil,
        artifacts: [CodeArtifact]? = nil,
        schedules: [CodeSchedule]? = nil
    ) -> MorphCodeStateSnapshot {
        MorphCodeStateSnapshot(
            memberId: memberId,
            memberOsUser: memberOsUser,
            hostRuntime: hostRuntime,
            daemonVersion: daemonVersion,
            projects: projects ?? self.projects,
            threads: threads ?? self.threads,
            approvals: approvals ?? self.approvals,
            questions: questions ?? self.questions,
            approvalRules: approvalRules,
            artifacts: artifacts ?? self.artifacts,
            plugins: plugins,
            accounts: accounts,
            availableModels: availableModels,
            schedules: schedules ?? self.schedules
        )
    }
}

public struct CodeGitFileChange: Codable, Sendable, Identifiable, Equatable {
    public var id: String { path }
    public let path: String
    public let status: String
    public let additions: Int
    public let deletions: Int
    public let staged: Bool?
    public let unstaged: Bool?
    public let untracked: Bool?
}

public struct CodeGitDiffHunk: Codable, Sendable, Identifiable, Equatable {
    public var id: Int { index }
    public let index: Int
    public let header: String
    public let oldStart: Int
    public let oldLines: Int
    public let newStart: Int
    public let newLines: Int
    public let patch: String
    public let lines: [String]
}

public struct CodeGitFileDiff: Codable, Sendable, Equatable {
    public let path: String
    public let staged: Bool
    public let untracked: Bool?
    public let additions: Int
    public let deletions: Int
    public let diff: String
    public let hunks: [CodeGitDiffHunk]
}

public struct CodeTerminalSession: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let projectId: String
    public let threadId: String?
    public let cwd: String
    public let shell: String
    public let cols: Int
    public let rows: Int
    public var running: Bool
    public var exitCode: Int?
    public let createdAt: String
}

public struct CodeTerminalStreamEvent: Codable, Sendable, Equatable {
    public let type: String
    public let data: String?
    public let exitCode: Int?
}

public struct CodeForkThreadResponse: Codable, Sendable, Equatable {
    public let thread: CodeThread
    public let messages: [CodeMessage]
    public let nativeFork: Bool?

    public init(thread: CodeThread, messages: [CodeMessage], nativeFork: Bool? = nil) {
        self.thread = thread
        self.messages = messages
        self.nativeFork = nativeFork
    }
}

public struct CodeCompactThreadResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let summary: String?
    public let thread: CodeThread?
    public let usage: CodeTokenUsage?
}

public struct CodeGitCheckRun: Codable, Sendable, Identifiable, Equatable {
    public var id: String { name }
    public let name: String
    public let status: String
    public let conclusion: String
    public let url: String?
    public let runId: Int64?

    public init(name: String, status: String, conclusion: String, url: String? = nil, runId: Int64? = nil) {
        self.name = name
        self.status = status
        self.conclusion = conclusion
        self.url = url
        self.runId = runId
    }
}

public struct CodeGitPRReviewComment: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let author: String
    public let body: String
    public let createdAt: String
    public let url: String?

    public init(id: String, author: String, body: String, createdAt: String, url: String? = nil) {
        self.id = id
        self.author = author
        self.body = body
        self.createdAt = createdAt
        self.url = url
    }
}

public struct CodeGitPRReviewThread: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let path: String
    public let line: Int?
    public let isResolved: Bool
    public let comments: [CodeGitPRReviewComment]

    public init(id: String, path: String, line: Int? = nil, isResolved: Bool = false, comments: [CodeGitPRReviewComment] = []) {
        self.id = id
        self.path = path
        self.line = line
        self.isResolved = isResolved
        self.comments = comments
    }
}

public struct CodeGitPRDetails: Codable, Sendable, Equatable {
    public let pr: CodeGitPullRequest
    public let body: String?
    public let reviewThreads: [CodeGitPRReviewThread]
    public let issueComments: [CodeGitPRReviewComment]

    public init(
        pr: CodeGitPullRequest,
        body: String? = nil,
        reviewThreads: [CodeGitPRReviewThread] = [],
        issueComments: [CodeGitPRReviewComment] = []
    ) {
        self.pr = pr
        self.body = body
        self.reviewThreads = reviewThreads
        self.issueComments = issueComments
    }
}

public struct CodeGitCILogResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let check: String?
    public let runId: Int64?
    public let log: String
    public let truncated: Bool?

    public init(ok: Bool, check: String? = nil, runId: Int64? = nil, log: String, truncated: Bool? = nil) {
        self.ok = ok
        self.check = check
        self.runId = runId
        self.log = log
        self.truncated = truncated
    }
}

public struct CodeGitCommitEntry: Codable, Sendable, Identifiable, Equatable {
    public var id: String { sha }
    public let sha: String
    public let shortSha: String
    public let subject: String
    public let author: String
    public let date: String
    public let relativeDate: String
    public let filesChanged: Int?
    public let additions: Int?
    public let deletions: Int?

    public init(
        sha: String,
        shortSha: String,
        subject: String,
        author: String,
        date: String,
        relativeDate: String,
        filesChanged: Int? = nil,
        additions: Int? = nil,
        deletions: Int? = nil
    ) {
        self.sha = sha
        self.shortSha = shortSha
        self.subject = subject
        self.author = author
        self.date = date
        self.relativeDate = relativeDate
        self.filesChanged = filesChanged
        self.additions = additions
        self.deletions = deletions
    }
}

public struct CodeGitCommitDiff: Codable, Sendable, Equatable {
    public let commit: CodeGitCommitEntry
    public let files: [CodeGitFileChange]
    public let diff: String

    public init(commit: CodeGitCommitEntry, files: [CodeGitFileChange], diff: String) {
        self.commit = commit
        self.files = files
        self.diff = diff
    }
}

public struct CodeReviewFinding: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let severity: String
    public let file: String
    public let line: Int?
    public let title: String
    public let detail: String
    public let suggestion: String?

    public init(
        id: String,
        severity: String,
        file: String,
        line: Int? = nil,
        title: String,
        detail: String,
        suggestion: String? = nil
    ) {
        self.id = id
        self.severity = severity
        self.file = file
        self.line = line
        self.title = title
        self.detail = detail
        self.suggestion = suggestion
    }
}

public struct CodeReviewResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let scope: String
    public let summary: String
    public let findings: [CodeReviewFinding]
    public let model: String?

    public init(ok: Bool, scope: String, summary: String, findings: [CodeReviewFinding], model: String? = nil) {
        self.ok = ok
        self.scope = scope
        self.summary = summary
        self.findings = findings
        self.model = model
    }
}

public struct CodeCLISessionSummary: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let provider: String
    public let cwd: String
    public let projectName: String
    public let title: String
    public let updatedAt: String
    public let messageCount: Int
    public let sourcePath: String?

    public init(
        id: String,
        provider: String,
        cwd: String,
        projectName: String,
        title: String,
        updatedAt: String,
        messageCount: Int,
        sourcePath: String? = nil
    ) {
        self.id = id
        self.provider = provider
        self.cwd = cwd
        self.projectName = projectName
        self.title = title
        self.updatedAt = updatedAt
        self.messageCount = messageCount
        self.sourcePath = sourcePath
    }
}

public struct CodeCLISessionHandoff: Codable, Sendable, Equatable {
    public let provider: String
    public let sessionId: String?
    public let cwd: String?
    public let command: String?
    public let available: Bool
    public let reason: String?

    public init(
        provider: String,
        sessionId: String? = nil,
        cwd: String? = nil,
        command: String? = nil,
        available: Bool,
        reason: String? = nil
    ) {
        self.provider = provider
        self.sessionId = sessionId
        self.cwd = cwd
        self.command = command
        self.available = available
        self.reason = reason
    }
}

public struct CodeGitPullRequest: Codable, Sendable, Identifiable, Equatable {
    public var id: Int { number }
    public let number: Int
    public let title: String
    public let state: String
    public let url: String
    public let baseBranch: String
    public let headBranch: String
    public let isDraft: Bool?
    public let mergeable: String?
    public let reviewStatus: String?
    public let checks: [CodeGitCheckRun]?
}

public struct CodeGitPRStatusResponse: Codable, Sendable, Equatable {
    public let available: Bool
    public let pr: CodeGitPullRequest?
    public let error: String?

    public init(available: Bool, pr: CodeGitPullRequest? = nil, error: String? = nil) {
        self.available = available
        self.pr = pr
        self.error = error
    }
}

public struct CodeGitBranchDiff: Codable, Sendable, Equatable {
    public let baseBranch: String
    public let headBranch: String
    public let ahead: Int
    public let behind: Int
    public let files: [CodeGitFileChange]
    public let diff: String
}

public struct CodeGitStashEntry: Codable, Sendable, Identifiable, Equatable {
    public var id: String { ref }
    public let ref: String
    public let message: String
}

public struct CodeGitOpResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let output: String?
    public let git: CodeGitStatus?
    public let stashes: [CodeGitStashEntry]?
    public let pr: CodeGitPullRequest?
}

public struct CodeWorkspaceTreeEntry: Codable, Sendable, Identifiable, Equatable, Hashable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let isDir: Bool
    public let sizeBytes: Int64?
    public let ext: String?
}

public struct CodeWorkspaceTreeResponse: Codable, Sendable, Equatable {
    public let root: String
    public let path: String
    public let entries: [CodeWorkspaceTreeEntry]
}

public struct CodeSkillItem: Codable, Sendable, Identifiable, Equatable, Hashable {
    public var id: String { "\(source):\(name)" }
    public let name: String
    public let description: String
    public let source: String
    public let path: String
    public let content: String?

    public init(name: String, description: String, source: String, path: String, content: String? = nil) {
        self.name = name
        self.description = description
        self.source = source
        self.path = path
        self.content = content
    }
}

public struct CodeMCPServerConfig: Codable, Sendable, Identifiable, Equatable {
    public var id: String { name }
    public var name: String
    public var transport: String
    public var command: String?
    public var args: [String]?
    public var url: String?
    public var headers: [String: String]?
    public var headerKeys: [String]?
    public var env: [String: String]?
    public var envKeys: [String]?
    public var enabled: Bool
    public var source: String?

    public init(
        name: String,
        transport: String = "stdio",
        command: String? = nil,
        args: [String]? = nil,
        url: String? = nil,
        headers: [String: String]? = nil,
        headerKeys: [String]? = nil,
        env: [String: String]? = nil,
        envKeys: [String]? = nil,
        enabled: Bool = true,
        source: String? = "custom"
    ) {
        self.name = name
        self.transport = transport
        self.command = command
        self.args = args
        self.url = url
        self.headers = headers
        self.headerKeys = headerKeys
        self.env = env
        self.envKeys = envKeys
        self.enabled = enabled
        self.source = source
    }
}

public struct CodeHarnessHook: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    public var event: String // PreToolUse, PostToolUse, Notification, Stop
    public var matcher: String
    public var command: String
    public var scope: String // global, project
    public var enabled: Bool

    public init(
        id: String = UUID().uuidString,
        event: String = "PreToolUse",
        matcher: String = "Bash",
        command: String = "",
        scope: String = "global",
        enabled: Bool = true
    ) {
        self.id = id
        self.event = event
        self.matcher = matcher
        self.command = command
        self.scope = scope
        self.enabled = enabled
    }
}

public struct CodeHarnessPermissionRule: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    public var effect: String // allow, ask, deny
    public var tool: String
    public var pattern: String
    public var scope: String // global, project

    public init(
        id: String = UUID().uuidString,
        effect: String = "deny",
        tool: String = "Bash",
        pattern: String = "",
        scope: String = "global"
    ) {
        self.id = id
        self.effect = effect
        self.tool = tool
        self.pattern = pattern
        self.scope = scope
    }
}

public enum CodeProviderHarnessMode: String, Codable, CaseIterable, Identifiable, Sendable, Hashable {
    case morphcode = "morphcode"
    case native = "native"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .morphcode: return "morphcode"
        case .native: return L("Native CLI")
        }
    }
}

public struct CodeHarnessConfig: Codable, Sendable, Equatable {
    public var agentsMd: String
    public let agentsMdPath: String?
    public var projectAgentsMd: String?
    public let projectAgentsPath: String?
    public var mcpServers: [CodeMCPServerConfig]
    public var hooks: [CodeHarnessHook]?
    public var permissionRules: [CodeHarnessPermissionRule]?
    public var autoCompactEnabled: Bool?
    public var autoCompactTokens: Int?
    public var networkSandbox: String?
    public var providerHarnesses: [String: String]?
    public var nativeCliAvailable: [String: Bool]?
    public var orchestratorModel: String?
    public var workerDefaultModel: String?
    public var workerEffort: String?
    public var workerHarnesses: [String: String]?

    public init(
        agentsMd: String = "",
        agentsMdPath: String? = nil,
        projectAgentsMd: String? = nil,
        projectAgentsPath: String? = nil,
        mcpServers: [CodeMCPServerConfig] = [],
        hooks: [CodeHarnessHook]? = nil,
        permissionRules: [CodeHarnessPermissionRule]? = nil,
        autoCompactEnabled: Bool? = nil,
        autoCompactTokens: Int? = nil,
        networkSandbox: String? = nil,
        providerHarnesses: [String: String]? = nil,
        nativeCliAvailable: [String: Bool]? = nil,
        orchestratorModel: String? = nil,
        workerDefaultModel: String? = nil,
        workerEffort: String? = nil,
        workerHarnesses: [String: String]? = nil
    ) {
        self.agentsMd = agentsMd
        self.agentsMdPath = agentsMdPath
        self.projectAgentsMd = projectAgentsMd
        self.projectAgentsPath = projectAgentsPath
        self.mcpServers = mcpServers
        self.hooks = hooks
        self.permissionRules = permissionRules
        self.autoCompactEnabled = autoCompactEnabled
        self.autoCompactTokens = autoCompactTokens
        self.networkSandbox = networkSandbox
        self.providerHarnesses = providerHarnesses
        self.nativeCliAvailable = nativeCliAvailable
        self.orchestratorModel = orchestratorModel
        self.workerDefaultModel = workerDefaultModel
        self.workerEffort = workerEffort
        self.workerHarnesses = workerHarnesses
    }

    public func harnessMode(for provider: String) -> CodeProviderHarnessMode {
        let key = provider.lowercased()
        let raw = providerHarnesses?[key]?.lowercased() ?? "morphcode"
        return CodeProviderHarnessMode(rawValue: raw) ?? .morphcode
    }

    /// The server's auto-compaction token limit when the member never picked one.
    public static let defaultAutoCompactTokens = 500_000

    /// The limit the member's threads compact at, falling back to the server default.
    public var effectiveAutoCompactTokens: Int {
        autoCompactTokens ?? Self.defaultAutoCompactTokens
    }

    /// A token count as the settings show it: 500000 reads "500k", 1000000 reads "1M".
    public static func tokenLimitLabel(_ tokens: Int) -> String {
        if tokens >= 1_000_000, tokens % 1_000_000 == 0 { return "\(tokens / 1_000_000)M" }
        return "\(tokens / 1_000)k"
    }
}

public struct CodeThreadExportResponse: Codable, Sendable, Equatable {
    public let filename: String
    public let markdown: String
}

public struct CodeDaemonHealth: Codable, Sendable, Equatable {
    public let status: String?
    public let version: String?
    public let minAppVersion: String?
    public let protocolVersion: Int?
    public let capabilities: [String]?
}

public struct CodeGitCommitResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let commit: String?
    public let git: CodeGitStatus
}

public struct CodeGitWorktree: Codable, Sendable, Identifiable, Equatable {
    public var id: String { path }
    public let path: String
    public let branch: String
    public let head: String
    public let isMain: Bool?
}

public struct CodeGitStatus: Codable, Sendable, Equatable {
    public let isRepo: Bool
    public let workspace: String
    public let branch: String
    public let baseBranch: String?
    public let ahead: Int?
    public let behind: Int?
    public let hasRemote: Bool?
    public let stashCount: Int?
    public let branches: [String]
    public let files: [CodeGitFileChange]
    public let diff: String
    public let worktrees: [CodeGitWorktree]

    public init(
        isRepo: Bool,
        workspace: String,
        branch: String,
        baseBranch: String? = nil,
        ahead: Int? = nil,
        behind: Int? = nil,
        hasRemote: Bool? = nil,
        stashCount: Int? = nil,
        branches: [String],
        files: [CodeGitFileChange],
        diff: String,
        worktrees: [CodeGitWorktree]
    ) {
        self.isRepo = isRepo
        self.workspace = workspace
        self.branch = branch
        self.baseBranch = baseBranch
        self.ahead = ahead
        self.behind = behind
        self.hasRemote = hasRemote
        self.stashCount = stashCount
        self.branches = branches
        self.files = files
        self.diff = diff
        self.worktrees = worktrees
    }
}

public struct CodeWorktreeResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let branch: String
    public let worktreePath: String
    public let thread: CodeThread?
    public let setupOutput: String?
}

public struct CodeUploadRecord: Codable, Sendable, Equatable {
    public let id: String
    public let path: String
    public let name: String
    public let mimeType: String
    public let sizeBytes: Int64
    public let url: String
}

public struct CodeUploadResponse: Codable, Sendable, Equatable {
    public let upload: CodeUploadRecord
    public let artifact: CodeArtifact
}

public struct CodeThreadMessagesResponse: Codable, Sendable, Equatable {
    public let thread: CodeThread
    public let messages: [CodeMessage]
    public let artifacts: [CodeArtifact]
    public let hasMore: Bool?
    public let totalCount: Int?

    public init(
        thread: CodeThread,
        messages: [CodeMessage],
        artifacts: [CodeArtifact],
        hasMore: Bool? = nil,
        totalCount: Int? = nil
    ) {
        self.thread = thread
        self.messages = messages
        self.artifacts = artifacts
        self.hasMore = hasMore
        self.totalCount = totalCount
    }
}

public struct CodeSendMessageResponse: Codable, Sendable, Equatable {
    public let thread: CodeThread
    public let userMessage: CodeMessage
    /// The stored reply when the server waited for the turn; a background send answers before the reply
    /// exists, and the reply then arrives on the thread's stream.
    public let reply: CodeMessage?
    public let approval: CodeApproval?
}

/// What the server did with a request sent while a turn may be running: it went into that turn, waits in the
/// queue, or started a turn of its own when none ran.
public struct CodeFollowUpResponse: Codable, Sendable, Equatable {
    public let steered: Bool?
    public let queued: Bool?
    public let thread: CodeThread?
    public let userMessage: CodeMessage?
    public let reply: CodeMessage?
    public let approval: CodeApproval?
}

/// An edited request started from the conversation before it.
public struct CodeRewindResponse: Codable, Sendable, Equatable {
    public let thread: CodeThread
    public let userMessage: CodeMessage
    public let reply: CodeMessage?
    public let approval: CodeApproval?
    /// Files put back to how they were before the edited request.
    public let restored: [String]?
    /// Files left as they are because they changed again after the turn that wrote them.
    public let conflicts: [String]?
}

public struct CodeRevertResponse: Codable, Sendable, Equatable {
    /// The note the revert left in the conversation.
    public let message: CodeMessage
    public let restored: [String]
    public let conflicts: [String]?
}

public struct CodeExecResponse: Codable, Sendable, Equatable {
    public let block: CodeTurnBlock
    public let exitCode: Int
}

public struct CodeStreamEvent: Codable, Sendable, Equatable {
    public let type: String
    public let threadId: String?
    public let messageId: String?
    public let delta: String?
    public let error: String?
    public let account: String?
    public let title: String?
    public let block: CodeTurnBlock?
    public let approval: CodeApproval?
    public let question: CodeUserQuestion?
    public let usage: CodeTokenUsage?
    /// The stored reply on done and error, and the turn so far on snapshot.
    public let message: CodeMessage?
    /// The thread's state on ready, done and error.
    public let thread: CodeThread?
    public let timestamp: String?

    public init(
        type: String,
        threadId: String? = nil,
        messageId: String? = nil,
        delta: String? = nil,
        error: String? = nil,
        account: String? = nil,
        title: String? = nil,
        block: CodeTurnBlock? = nil,
        approval: CodeApproval? = nil,
        question: CodeUserQuestion? = nil,
        usage: CodeTokenUsage? = nil,
        message: CodeMessage? = nil,
        thread: CodeThread? = nil,
        timestamp: String? = nil
    ) {
        self.type = type
        self.threadId = threadId
        self.messageId = messageId
        self.delta = delta
        self.error = error
        self.account = account
        self.title = title
        self.block = block
        self.approval = approval
        self.question = question
        self.usage = usage
        self.message = message
        self.thread = thread
        self.timestamp = timestamp
    }
}

extension CodeStreamEvent {
    /// What a thread's stream ends with when the daemon no longer has the thread.
    static func gone(threadId: String) -> CodeStreamEvent {
        CodeStreamEvent(type: "gone", threadId: threadId)
    }
}
