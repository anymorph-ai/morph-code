import Foundation

/// Per-thread override controlling how local and team memory interact with a Morph Code thread.
public enum CodeMemoryMode: String, Codable, CaseIterable, Sendable, Hashable {
    case inherit = "inherit"
    case readOnly = "read_only"
    case teamOnly = "team_only"
    case off = "off"

    public var label: String {
        switch self {
        case .inherit: return L("Default")
        case .readOnly: return L("Read-Only")
        case .teamOnly: return L("Shared Memory Only")
        case .off: return L("Turn Off")
        }
    }

    public var detail: String {
        switch self {
        case .inherit: return L("Inject summaries · Search · Auto-extract")
        case .readOnly: return L("Search memory only · Exclude this thread from extraction")
        case .teamOnly: return L("Read Shared Memory only · Hide personal memory")
        case .off: return L("Turn off injection, search, and extraction")
        }
    }
}

public enum CodeMemoryScope: String, Codable, CaseIterable, Identifiable, Sendable, Hashable {
    case global
    case project

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .global: return L("Global")
        case .project: return L("Project")
        }
    }
}

public enum CodeMemoryKind: String, Codable, CaseIterable, Sendable, Hashable {
    case preference
    case feedback
    case decision
    case pitfall
    case workflow
    case fact
    case reference

    public var label: String {
        switch self {
        case .preference: return L("Preference")
        case .feedback: return L("Feedback")
        case .decision: return L("Decision")
        case .pitfall: return L("Pitfall")
        case .workflow: return L("Workflow")
        case .fact: return L("Fact")
        case .reference: return L("Reference")
        }
    }
}

public enum CodeMemoryItemStatus: String, Codable, CaseIterable, Sendable, Hashable {
    case active
    case superseded
    case archived
    case forgotten

    public var label: String {
        switch self {
        case .active: return L("Active")
        case .superseded: return L("Superseded")
        case .archived: return L("Archived")
        case .forgotten: return L("Forgotten")
        }
    }
}

public struct CodeMemoryConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var allowToolAssistedMemories: Bool
    public var includeImportedSessions: Bool
    public var extractModel: String
    public var extractReasoningEffort: String
    public var consolidateModel: String
    public var idleMinutes: Int
    public var consolidateMinOutputs: Int
    public var consolidateCooldownMinutes: Int
    public var consolidateMaxAgeHours: Int
    public var minAgyQuotaPct: Int
    public var maxGlobalSummaryTokens: Int
    public var maxProjectSummaryTokens: Int
    public var maxGlobalMemoryTokens: Int
    public var maxProjectMemoryTokens: Int
    public var disableCodexNativeMemory: Bool
    public var disableClaudeAutoMemory: Bool
    public var excludedRepoKeys: [String]

    public init(
        enabled: Bool = false,
        allowToolAssistedMemories: Bool = false,
        includeImportedSessions: Bool = false,
        extractModel: String = "gpt-6-luna",
        extractReasoningEffort: String = "low",
        consolidateModel: String = "agy/gemini-4-neon-medium",
        idleMinutes: Int = 20,
        consolidateMinOutputs: Int = 3,
        consolidateCooldownMinutes: Int = 30,
        consolidateMaxAgeHours: Int = 4,
        minAgyQuotaPct: Int = 20,
        maxGlobalSummaryTokens: Int = 900,
        maxProjectSummaryTokens: Int = 1400,
        maxGlobalMemoryTokens: Int = 3500,
        maxProjectMemoryTokens: Int = 5000,
        disableCodexNativeMemory: Bool = true,
        disableClaudeAutoMemory: Bool = false,
        excludedRepoKeys: [String] = []
    ) {
        self.enabled = enabled
        self.allowToolAssistedMemories = allowToolAssistedMemories
        self.includeImportedSessions = includeImportedSessions
        self.extractModel = extractModel
        self.extractReasoningEffort = extractReasoningEffort
        self.consolidateModel = consolidateModel
        self.idleMinutes = idleMinutes
        self.consolidateMinOutputs = consolidateMinOutputs
        self.consolidateCooldownMinutes = consolidateCooldownMinutes
        self.consolidateMaxAgeHours = consolidateMaxAgeHours
        self.minAgyQuotaPct = minAgyQuotaPct
        self.maxGlobalSummaryTokens = maxGlobalSummaryTokens
        self.maxProjectSummaryTokens = maxProjectSummaryTokens
        self.maxGlobalMemoryTokens = maxGlobalMemoryTokens
        self.maxProjectMemoryTokens = maxProjectMemoryTokens
        self.disableCodexNativeMemory = disableCodexNativeMemory
        self.disableClaudeAutoMemory = disableClaudeAutoMemory
        self.excludedRepoKeys = excludedRepoKeys
    }
}

public struct CodeMemoryStatus: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var pendingExtractCount: Int
    public var unconsolidatedCount: Int
    public var totalItems: Int
    public var activeItems: Int
    public var pinnedItems: Int
    public var suggestedPruneCount: Int
    public var rolloutCount: Int
    public var snapshotCount: Int
    public var lastExtractAt: String?
    public var lastConsolidateAt: String?
    public var lastError: String?
    public var lastErrorPhase: String?
    public var agyQuotaRemainingPct: Double?
    public var agyQuotaGuardBlocked: Bool
    public var minAgyQuotaPct: Int
    public var consolidating: Bool
    public var extracting: Bool
    public var repoKeys: [String]

    public init(
        enabled: Bool = false,
        pendingExtractCount: Int = 0,
        unconsolidatedCount: Int = 0,
        totalItems: Int = 0,
        activeItems: Int = 0,
        pinnedItems: Int = 0,
        suggestedPruneCount: Int = 0,
        rolloutCount: Int = 0,
        snapshotCount: Int = 0,
        lastExtractAt: String? = nil,
        lastConsolidateAt: String? = nil,
        lastError: String? = nil,
        lastErrorPhase: String? = nil,
        agyQuotaRemainingPct: Double? = nil,
        agyQuotaGuardBlocked: Bool = false,
        minAgyQuotaPct: Int = 20,
        consolidating: Bool = false,
        extracting: Bool = false,
        repoKeys: [String] = []
    ) {
        self.enabled = enabled
        self.pendingExtractCount = pendingExtractCount
        self.unconsolidatedCount = unconsolidatedCount
        self.totalItems = totalItems
        self.activeItems = activeItems
        self.pinnedItems = pinnedItems
        self.suggestedPruneCount = suggestedPruneCount
        self.rolloutCount = rolloutCount
        self.snapshotCount = snapshotCount
        self.lastExtractAt = lastExtractAt
        self.lastConsolidateAt = lastConsolidateAt
        self.lastError = lastError
        self.lastErrorPhase = lastErrorPhase
        self.agyQuotaRemainingPct = agyQuotaRemainingPct
        self.agyQuotaGuardBlocked = agyQuotaGuardBlocked
        self.minAgyQuotaPct = minAgyQuotaPct
        self.consolidating = consolidating
        self.extracting = extracting
        self.repoKeys = repoKeys
    }
}

public struct CodeMemoryItem: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var scope: CodeMemoryScope
    public var repoKey: String?
    public var kind: CodeMemoryKind
    public var title: String
    public var content: String
    public var confidence: Double
    public var stability: String
    public var source: String
    public var pinned: Bool
    public var status: CodeMemoryItemStatus
    public var supersededBy: String?
    public var entities: [String]?
    public var evidenceQuote: String?
    public var sourceThreadId: String?
    public var sourceMsgSeq: Int?
    public var observedDate: String?
    public var firstSeenAt: String?
    public var lastConfirmedAt: String?
    public var confirmCount: Int
    public var usageCount: Int
    public var lastUsedAt: String?
    public var updatedAt: String?
    public var suggestedPrune: String?
    public var shareSuggested: Bool?
    public var shareReason: String?

    public init(
        id: String,
        scope: CodeMemoryScope,
        repoKey: String? = nil,
        kind: CodeMemoryKind = .fact,
        title: String,
        content: String,
        confidence: Double = 0.9,
        stability: String = "durable",
        source: String = "manual",
        pinned: Bool = false,
        status: CodeMemoryItemStatus = .active,
        supersededBy: String? = nil,
        entities: [String]? = nil,
        evidenceQuote: String? = nil,
        sourceThreadId: String? = nil,
        sourceMsgSeq: Int? = nil,
        observedDate: String? = nil,
        firstSeenAt: String? = nil,
        lastConfirmedAt: String? = nil,
        confirmCount: Int = 1,
        usageCount: Int = 0,
        lastUsedAt: String? = nil,
        updatedAt: String? = nil,
        suggestedPrune: String? = nil,
        shareSuggested: Bool? = nil,
        shareReason: String? = nil
    ) {
        self.id = id
        self.scope = scope
        self.repoKey = repoKey
        self.kind = kind
        self.title = title
        self.content = content
        self.confidence = confidence
        self.stability = stability
        self.source = source
        self.pinned = pinned
        self.status = status
        self.supersededBy = supersededBy
        self.entities = entities
        self.evidenceQuote = evidenceQuote
        self.sourceThreadId = sourceThreadId
        self.sourceMsgSeq = sourceMsgSeq
        self.observedDate = observedDate
        self.firstSeenAt = firstSeenAt
        self.lastConfirmedAt = lastConfirmedAt
        self.confirmCount = confirmCount
        self.usageCount = usageCount
        self.lastUsedAt = lastUsedAt
        self.updatedAt = updatedAt
        self.suggestedPrune = suggestedPrune
        self.shareSuggested = shareSuggested
        self.shareReason = shareReason
    }
}

public struct CodeMemoryItemCreateInput: Codable, Sendable {
    public var scope: CodeMemoryScope?
    public var repoKey: String?
    public var projectId: String?
    public var kind: CodeMemoryKind?
    public var title: String?
    public var content: String
    public var pinned: Bool?

    public init(
        scope: CodeMemoryScope? = nil,
        repoKey: String? = nil,
        projectId: String? = nil,
        kind: CodeMemoryKind? = nil,
        title: String? = nil,
        content: String,
        pinned: Bool? = true
    ) {
        self.scope = scope
        self.repoKey = repoKey
        self.projectId = projectId
        self.kind = kind
        self.title = title
        self.content = content
        self.pinned = pinned
    }
}

public struct CodeMemoryItemPatchInput: Codable, Sendable {
    public var title: String?
    public var content: String?
    public var kind: CodeMemoryKind?
    public var pinned: Bool?
    public var status: CodeMemoryItemStatus?
    public var suggestedPrune: String?

    public init(
        title: String? = nil,
        content: String? = nil,
        kind: CodeMemoryKind? = nil,
        pinned: Bool? = nil,
        status: CodeMemoryItemStatus? = nil,
        suggestedPrune: String? = nil
    ) {
        self.title = title
        self.content = content
        self.kind = kind
        self.pinned = pinned
        self.status = status
        self.suggestedPrune = suggestedPrune
    }
}

public struct CodeMemorySummaries: Codable, Equatable, Sendable {
    public var repoKey: String?
    public var globalSummary: String
    public var globalSummaryTokens: Int
    public var globalHandbook: String
    public var globalHandbookTokens: Int
    public var projectSummary: String?
    public var projectSummaryTokens: Int
    public var projectHandbook: String?
    public var projectHandbookTokens: Int

    public init(
        repoKey: String? = nil,
        globalSummary: String = "",
        globalSummaryTokens: Int = 0,
        globalHandbook: String = "",
        globalHandbookTokens: Int = 0,
        projectSummary: String? = nil,
        projectSummaryTokens: Int = 0,
        projectHandbook: String? = nil,
        projectHandbookTokens: Int = 0
    ) {
        self.repoKey = repoKey
        self.globalSummary = globalSummary
        self.globalSummaryTokens = globalSummaryTokens
        self.globalHandbook = globalHandbook
        self.globalHandbookTokens = globalHandbookTokens
        self.projectSummary = projectSummary
        self.projectSummaryTokens = projectSummaryTokens
        self.projectHandbook = projectHandbook
        self.projectHandbookTokens = projectHandbookTokens
    }
}

public struct CodeMemoryRollout: Codable, Identifiable, Equatable, Sendable {
    public var id: String { fileName.isEmpty ? slug : fileName }
    public var threadId: String?
    public var repoKey: String?
    public var slug: String
    public var fileName: String
    public var rolloutSummary: String?
    public var content: String?
    public var updatedAt: String?

    public init(
        threadId: String? = nil,
        repoKey: String? = nil,
        slug: String,
        fileName: String = "",
        rolloutSummary: String? = nil,
        content: String? = nil,
        updatedAt: String? = nil
    ) {
        self.threadId = threadId
        self.repoKey = repoKey
        self.slug = slug
        self.fileName = fileName
        self.rolloutSummary = rolloutSummary
        self.content = content
        self.updatedAt = updatedAt
    }
}

public struct CodeMemoryRun: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var phase: String
    public var modelId: String
    public var reasoningEffort: String?
    public var routedAccount: String?
    public var inputCount: Int
    public var tokensIn: Int
    public var tokensOut: Int
    public var durationMs: Int64
    public var budgetRetried: Bool
    public var budgetFallback: Bool
    public var status: String
    public var error: String?
    public var snapshotDir: String?
    public var createdAt: String

    public init(
        id: String,
        phase: String,
        modelId: String = "",
        reasoningEffort: String? = nil,
        routedAccount: String? = nil,
        inputCount: Int = 0,
        tokensIn: Int = 0,
        tokensOut: Int = 0,
        durationMs: Int64 = 0,
        budgetRetried: Bool = false,
        budgetFallback: Bool = false,
        status: String = "done",
        error: String? = nil,
        snapshotDir: String? = nil,
        createdAt: String = ""
    ) {
        self.id = id
        self.phase = phase
        self.modelId = modelId
        self.reasoningEffort = reasoningEffort
        self.routedAccount = routedAccount
        self.inputCount = inputCount
        self.tokensIn = tokensIn
        self.tokensOut = tokensOut
        self.durationMs = durationMs
        self.budgetRetried = budgetRetried
        self.budgetFallback = budgetFallback
        self.status = status
        self.error = error
        self.snapshotDir = snapshotDir
        self.createdAt = createdAt
    }
}

public struct CodeMemorySnapshot: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var createdAt: String
    public var itemCount: Int

    public init(id: String, createdAt: String, itemCount: Int) {
        self.id = id
        self.createdAt = createdAt
        self.itemCount = itemCount
    }
}

public struct CodeMemoryConsolidateResult: Codable, Equatable, Sendable {
    public var ok: Bool?
    public var skipped: Bool?
    public var skippedReason: String?
    public var deferred: Bool?
    public var deferReason: String?
    public var runId: String?
    public var snapshotId: String?
    public var stage1Processed: Int?
    public var actionsApplied: Int?
    public var pinnedProtected: Int?
    public var budgetRetried: Bool?
    public var budgetFallback: Bool?
}

public struct CodeMemoryExtractResult: Codable, Equatable, Sendable {
    public var ok: Bool?
    public var skipped: Bool?
    public var skippedReason: String?
    public var keptItems: Int?
    public var droppedItems: Int?
    public var extracted: Int?
}

/// Parsed `/memory` composer slash command supporting arguments on submission.
/// - `/memory` -> open Memory settings
/// - `/memory on` | `/memory readonly` | `/memory teamonly` | `/memory off` -> set current thread's MemoryMode
/// - `/memory remember <text>` -> immediately save a pinned personal manual note
/// - `/memory share <text>` -> immediately save a policy-checked team memory item
/// - `/memory forget <query>` -> search and confirm forgetting matching item(s)
/// - `/memory consolidate` -> trigger Phase 2 consolidation immediately
public enum CodeMemoryCommand: Equatable, Sendable {
    case openSettings
    case setMode(CodeMemoryMode)
    case remember(String)
    case share(String)
    case forget(String)
    case consolidate(force: Bool)
    case help(String)

    public static let usageHelp = L("Usage: /memory [on|readonly|teamonly|off|remember <text>|share <text>|forget <query>|consolidate]")

    public static func parse(_ raw: String) -> CodeMemoryCommand? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard lower == "/memory" || lower.hasPrefix("/memory ") || lower.hasPrefix("/memory\n") || lower.hasPrefix("/memory\t") else {
            return nil
        }
        let rest = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.isEmpty {
            return .openSettings
        }
        let splitIdx = rest.firstIndex(where: \.isWhitespace)
        let verb = (splitIdx.map { String(rest[..<$0]) } ?? rest).lowercased()
        let arg = splitIdx.map { String(rest[$0...]).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""

        switch verb {
        case "on", "inherit", "default", "켜기", "기본":
            return .setMode(.inherit)
        case "readonly", "read_only", "read-only", "ro", "읽기전용":
            return .setMode(.readOnly)
        case "teamonly", "team_only", "team-only", "team", "팀기억만", "팀만":
            return .setMode(.teamOnly)
        case "off", "disable", "끄기":
            return .setMode(.off)
        case "remember", "save", "add", "기억", "저장":
            guard !arg.isEmpty else {
                return .help(L("Enter something to remember. Example: /memory remember Always use pnpm"))
            }
            return .remember(arg)
        case "share", "propose", "공유", "제안":
            guard !arg.isEmpty else {
                return .help(L("Enter content to save to Shared Memory. Example: /memory share Run DB migrations before deploying"))
            }
            return .share(arg)
        case "forget", "delete", "remove", "잊기", "삭제":
            guard !arg.isEmpty else {
                return .help(L("Enter a search query or ID to forget. Example: /memory forget npm"))
            }
            return .forget(arg)
        case "consolidate", "sync", "merge", "통합":
            let force = arg.lowercased() == "force" || arg.lowercased() == "--force"
            return .consolidate(force: force)
        case "help", "?":
            return .help(usageHelp)
        default:
            return .help(usageHelp)
        }
    }
}
