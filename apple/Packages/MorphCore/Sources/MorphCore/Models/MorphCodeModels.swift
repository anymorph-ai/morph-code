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

/// How a new thread works, picked on the new-thread screen before its first request as in Codex.
public enum CodeNewThreadMode: String, CaseIterable, Sendable, Identifiable {
    /// Directly in the project's local folder on this Mac.
    case local
    /// In a new isolated git worktree on a dedicated branch.
    case worktree
    /// On a remote daemon.
    case cloud

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .local: return L("Local folder")
        case .worktree: return L("New worktree")
        case .cloud: return L("Remote")
        }
    }

    public var systemImage: String {
        switch self {
        case .local: return "laptopcomputer"
        case .worktree: return "arrow.triangle.branch"
        case .cloud: return "server.rack"
        }
    }

    public var target: CodeExecutionTarget {
        self == .cloud ? .cloud : .local
    }

    public static func choices(projectOnMac: Bool, isGitRepo: Bool, onGitHub: Bool = false) -> [CodeNewThreadMode] {
        isGitRepo ? [.local, .worktree] : [.local]
    }

    /// The way a new thread starts working out of `choices`: the one the member picked last time when it is offered
    /// (MR-0004), else the project's configured default when it is offered, else the first choice. `configured` is
    /// the raw `defaultThreadEnvMode` string from the project's settings or `morph.json`.
    public static func preferred(
        choices: [CodeNewThreadMode],
        remembered: CodeNewThreadMode?,
        configured: String?
    ) -> CodeNewThreadMode {
        if let remembered, choices.contains(remembered) {
            return remembered
        }
        if let configured,
           let mode = CodeNewThreadMode(rawValue: configured.trimmingCharacters(in: .whitespaces).lowercased()),
           choices.contains(mode) {
            return mode
        }
        return choices.first ?? .local
    }
}

/// The thread the new-thread screen makes with its first request: the folder project it goes in, nil while the
/// member has none, and how it works.
public struct CodeNewThreadDraft: Equatable, Sendable {
    public var projectId: String?
    public var mode: CodeNewThreadMode
    /// Whether `mode` is the default the app worked out rather than one the member or a device switch set, so it
    /// may be worked out again once the project's git status says a worktree is offered.
    public var followsDefaultMode: Bool

    public init(projectId: String?, mode: CodeNewThreadMode, followsDefaultMode: Bool = false) {
        self.projectId = projectId
        self.mode = mode
        self.followsDefaultMode = followsDefaultMode
    }
}

/// Execution permission mode.
/// Sensitive actions stay behind per-action approval.
/// Cases are listed in menu order, Full access first.
public enum CodeAccessMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case fullAccess = "full_access"
    case defaultPermissions = "default_permissions"
    case plan = "plan"

    /// The mode new threads and new scheduled tasks start in until the member picks another in Settings.
    public static let newThreadDefault: CodeAccessMode = .fullAccess

    public var id: String { rawValue }

    /// Normalizes shorthand aliases (e.g. `full`) and falls back to `defaultPermissions` for unknown values
    /// so one unexpected thread mode never breaks decoding of the entire workspace snapshot.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch raw {
        case Self.fullAccess.rawValue, "full", "full-access", "fullaccess":
            self = .fullAccess
        case Self.plan.rawValue:
            self = .plan
        default:
            self = .defaultPermissions
        }
    }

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
        case .defaultPermissions: return L("Runs directly inside the workspace folder; asks for approval for risky commands and local actions")
        case .fullAccess: return L("Runs commands and tools without approval. Financial actions and external sends still require approval.")
        case .plan: return L("Reads and analyzes files to build an execution plan only")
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

    /// Claude and Codex run their models at every level, and DeepSeek's API takes low, high and max. agy's tiers come
    /// with its live list.
    private static let allEfforts = CodeReasoningEffort.allCases.map(\.rawValue)

    private struct CachedCatalog: Sendable {
        let options: [CodeModelOption]
        let displayNameById: [String: String]
    }

    private static let enStringsTable: [String: String] = MorphLocalization.stringsTable(for: "en") ?? [:]
    private static let koStringsTable: [String: String] = MorphLocalization.stringsTable(for: "ko") ?? [:]
    private static let enCatalogCache: CachedCatalog = buildCatalogCache(code: "en")
    private static let koCatalogCache: CachedCatalog = buildCatalogCache(code: "ko")

    private static func buildCatalogCache(code: String) -> CachedCatalog {
        let primary = code == "ko" ? koStringsTable : enStringsTable
        @inline(__always)
        func lookup(_ key: String) -> String {
            primary[key] ?? enStringsTable[key] ?? key
        }
        let options: [CodeModelOption] = [
            CodeModelOption(id: "auto", name: lookup("Auto"), provider: "auto", detail: lookup("Auto-routes to an available AI Engine"), efforts: allEfforts),
            CodeModelOption(id: "orchestrator", name: lookup("Orchestrator"), provider: "orchestrator", detail: lookup("Breaks down tasks and delegates to workers in parallel__v2"), efforts: allEfforts),
            CodeModelOption(id: "agy/gemini-4-neon-medium", name: "Gemini 4 Neon", provider: "antigravity", detail: lookup("Official agy ACP · Balanced default")),
            CodeModelOption(id: "agy/gemini-4-neon-high", name: "Gemini 4 Neon", provider: "antigravity", detail: lookup("Official agy ACP · Multi-account isolation")),
            CodeModelOption(id: "agy/gemini-4-neon-xhigh", name: "Gemini 4 Neon XHigh", provider: "antigravity", detail: lookup("Top reasoning · agy ACP")),
            CodeModelOption(id: "agy/gemini-helium-high", name: "Gemini Helium", provider: "antigravity", detail: lookup("Standard coding · agy ACP")),
            CodeModelOption(id: "agy/gemini-3.8-flash-high", name: "Gemini 3.8 Flash", provider: "antigravity", detail: lookup("Ultra-fast responses · agy ACP")),
            CodeModelOption(id: "claude/claude-fable-5-2", name: "Claude Fable 5.2", provider: "claude", detail: lookup("Architecture · Long-running autonomous tasks"), efforts: allEfforts),
            CodeModelOption(id: "claude/claude-opus-5-5", name: "Claude Opus 5.5", provider: "claude", detail: lookup("Complex debugging · Reasoning"), efforts: allEfforts),
            CodeModelOption(id: "claude/claude-sonnet-5-5", name: "Claude Sonnet 5.5", provider: "claude", detail: lookup("Fast reading · Summaries · Reports"), efforts: allEfforts),
            CodeModelOption(id: "codex/gpt-6.3-astra", name: "GPT-6.3 Astra", provider: "codex", detail: lookup("Deep coding · Research · Analysis"), efforts: allEfforts),
            CodeModelOption(id: "codex/gpt-6.2-sol", name: "GPT-6.2 Sol", provider: "codex", detail: lookup("Balanced coding · Fast execution"), efforts: allEfforts),
            CodeModelOption(id: "deepseek/deepseek-v4.1-flash-ultrafast", name: "DeepSeek Ultrafast", provider: "deepseek", detail: lookup("Ultra-fast responses · Low-latency API"), efforts: ["low", "high", "max"]),
            CodeModelOption(id: "deepseek/deepseek-v4.1-flash-eco", name: "DeepSeek Eco", provider: "deepseek", detail: lookup("Simple edits · Low-cost API"), efforts: ["low", "high", "max"]),
        ]
        var names: [String: String] = [:]
        names.reserveCapacity(options.count)
        for option in options {
            names[option.id] = option.name
        }
        return CachedCatalog(options: options, displayNameById: names)
    }

    @inline(__always)
    private static func activeCatalogCache() -> CachedCatalog {
        MorphLocalization.activeCode == "ko" ? koCatalogCache : enCatalogCache
    }

    public static var catalog: [CodeModelOption] {
        activeCatalogCache().options
    }

    public static func displayName(for id: String, dynamic: [CodeModelOption] = []) -> String {
        let id = CodeModelMenu.canonical(id)
        if !dynamic.isEmpty, let found = dynamic.first(where: { $0.id == id }) {
            return found.name
        }
        if let cached = activeCatalogCache().displayNameById[id] {
            return cached
        }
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

/// Structured mid-turn model or reasoning-effort handoff boundary metadata attached to a `model_switch` block.
public struct CodeModelSwitchMeta: Codable, Sendable, Equatable {
    public let fromModel: String?
    public let toModel: String?
    public let fromEffort: CodeReasoningEffort?
    public let toEffort: CodeReasoningEffort?

    public init(
        fromModel: String? = nil,
        toModel: String? = nil,
        fromEffort: CodeReasoningEffort? = nil,
        toEffort: CodeReasoningEffort? = nil
    ) {
        self.fromModel = fromModel
        self.toModel = toModel
        self.fromEffort = fromEffort
        self.toEffort = toEffort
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
/// Scripts can come from the member's project settings (`source == "project"`) or from the repository's
/// `morph.json` (`source == "morph.json"`). The `morph.json` fields are optional so older servers still decode.
public struct CodeProjectScript: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    public var name: String
    public var command: String
    public var kind: String
    public var runOnWorktree: Bool?
    public var icon: String?
    /// `project` or `morph.json`.
    public var source: String?
    public var runOnWorktreeCreate: Bool?
    public var `async`: Bool?
    public var stopOnSettle: Bool?
    public var runOnSettle: Bool?
    public var previewUrl: String?
    public var autoOpenPreview: Bool?

    public init(
        id: String = UUID().uuidString,
        name: String,
        command: String,
        kind: String = "custom",
        runOnWorktree: Bool? = nil,
        icon: String? = nil,
        source: String? = nil,
        runOnWorktreeCreate: Bool? = nil,
        `async`: Bool? = nil,
        stopOnSettle: Bool? = nil,
        runOnSettle: Bool? = nil,
        previewUrl: String? = nil,
        autoOpenPreview: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.command = command
        self.kind = kind
        self.runOnWorktree = runOnWorktree
        self.icon = icon
        self.source = source
        self.runOnWorktreeCreate = runOnWorktreeCreate
        self.async = `async`
        self.stopOnSettle = stopOnSettle
        self.runOnSettle = runOnSettle
        self.previewUrl = previewUrl
        self.autoOpenPreview = autoOpenPreview
    }

    /// Whether the script is defined in the repository's `morph.json` rather than the project settings.
    public var isFromRepoConfig: Bool {
        source == "morph.json"
    }

    /// Whether the script runs when a new worktree is created, from either the legacy or the `morph.json` flag.
    public var runsOnWorktreeCreate: Bool {
        (runOnWorktree ?? false) || (runOnWorktreeCreate ?? false)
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
    /// Removes a thread's clean worktree when the thread settles. `nil` when the server predates the setting.
    public let autoCleanupWorktreeOnSettle: Bool?
    /// `local` or `worktree`, from the project settings or `morph.json`.
    public let defaultThreadEnvMode: String?
    /// Sibling repositories attached next to `workspacePath` (ENG-7636). `nil` when none or the server predates it.
    public var additionalRepos: [CodeProjectRepo]? = nil

    public init(
        id: String,
        memberId: String,
        name: String,
        kind: String? = nil,
        workspacePath: String,
        repoUrl: String? = nil,
        defaultTarget: CodeExecutionTarget = .cloud,
        defaultModel: String = "agy/gemini-4-neon-medium",
        scripts: [CodeProjectScript]? = nil,
        createdAt: String,
        updatedAt: String,
        autoCleanupWorktreeOnSettle: Bool? = nil,
        defaultThreadEnvMode: String? = nil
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
        self.autoCleanupWorktreeOnSettle = autoCleanupWorktreeOnSettle
        self.defaultThreadEnvMode = defaultThreadEnvMode
    }

    /// Whether this is the project the server keeps for conversations that belong to no folder. Morph Code no longer
    /// offers conversations, so the app hides this project and its threads.
    public var isConversations: Bool {
        kind == "chats"
    }

    /// The GitHub repository the project's folder is a clone of, as lowercase owner/name. It pairs a Mac project with
    /// the server's clone of the same repository.
    public var gitHubRepo: String? {
        guard let repoUrl, !repoUrl.isEmpty else { return nil }
        return Self.parseGitHubRepoUTF8(repoUrl)
    }

    private static let githubHostLower: [UInt8] = Array("github.com".utf8)

    private static func parseGitHubRepoUTF8(_ raw: String) -> String? {
        let bytes = Array(raw.utf8)
        let n = bytes.count
        // Find "://"
        var schemeEnd = -1
        var i = 0
        while i + 2 < n {
            let b = bytes[i]
            if b == 0x3A && bytes[i + 1] == 0x2F && bytes[i + 2] == 0x2F {
                schemeEnd = i
                break
            }
            // RFC 3986 scheme bytes: ALPHA / DIGIT / "+" / "-" / "."
            let isSchemeChar = (b >= 0x41 && b <= 0x5A)
                || (b >= 0x61 && b <= 0x7A)
                || (i > 0 && ((b >= 0x30 && b <= 0x39) || b == 0x2B || b == 0x2D || b == 0x2E))
            if !isSchemeChar {
                return nil
            }
            i += 1
        }
        guard schemeEnd > 0 else { return nil }
        let authorityStart = schemeEnd + 3
        guard authorityStart < n else { return nil }

        // Authority ends at '/', '?', '#', or end of string.
        var authorityEnd = authorityStart
        while authorityEnd < n {
            let b = bytes[authorityEnd]
            if b == 0x2F || b == 0x3F || b == 0x23 { break }
            if b <= 0x20 || b == 0x7F { return nil }
            authorityEnd += 1
        }

        // Strip optional userinfo (`user@`) and port (`:443`).
        var hostStart = authorityStart
        for idx in authorityStart..<authorityEnd where bytes[idx] == 0x40 { // '@'
            hostStart = idx + 1
        }
        var hostEnd = authorityEnd
        for idx in hostStart..<authorityEnd where bytes[idx] == 0x3A { // ':'
            hostEnd = idx
            break
        }
        guard hostEnd - hostStart == githubHostLower.count else { return nil }
        for offset in 0..<githubHostLower.count {
            var c = bytes[hostStart + offset]
            if c >= 0x41 && c <= 0x5A { c &+= 0x20 }
            if c != githubHostLower[offset] { return nil }
        }

        guard authorityEnd < n, bytes[authorityEnd] == 0x2F else { return nil }

        // Path ends at '?', '#', or end.
        var pathEnd = authorityEnd
        var hasPercentOrNonASCII = false
        while pathEnd < n {
            let b = bytes[pathEnd]
            if b == 0x3F || b == 0x23 { break }
            if b <= 0x20 || b == 0x7F { return nil }
            if b == 0x25 || b >= 0x80 { hasPercentOrNonASCII = true }
            pathEnd += 1
        }

        if hasPercentOrNonASCII {
            guard let url = URL(string: raw), url.host?.lowercased() == "github.com" else { return nil }
            var path = url.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if path.hasSuffix(".git") { path.removeLast(4) }
            return path.split(separator: "/").count == 2 ? path : nil
        }

        // Trim leading and trailing '/'.
        var pStart = authorityEnd
        while pStart < pathEnd && bytes[pStart] == 0x2F { pStart += 1 }
        var pEnd = pathEnd
        while pEnd > pStart && bytes[pEnd - 1] == 0x2F { pEnd -= 1 }

        // Strip optional case-insensitive ".git" suffix.
        if pEnd - pStart >= 4 {
            let b0 = bytes[pEnd - 4]
            var b1 = bytes[pEnd - 3]; if b1 >= 0x41 && b1 <= 0x5A { b1 &+= 0x20 }
            var b2 = bytes[pEnd - 2]; if b2 >= 0x41 && b2 <= 0x5A { b2 &+= 0x20 }
            var b3 = bytes[pEnd - 1]; if b3 >= 0x41 && b3 <= 0x5A { b3 &+= 0x20 }
            if b0 == 0x2E && b1 == 0x67 && b2 == 0x69 && b3 == 0x74 {
                pEnd -= 4
            }
        }
        guard pEnd > pStart else { return nil }

        // Require exactly 2 non-empty '/'-delimited segments and build lowercased ASCII string in one pass.
        var segments = 0
        var inSegment = false
        var out: [UInt8] = []
        out.reserveCapacity(pEnd - pStart)
        for idx in pStart..<pEnd {
            var b = bytes[idx]
            if b == 0x2F {
                inSegment = false
            } else {
                if !inSegment {
                    segments += 1
                    if segments > 2 { return nil }
                    inSegment = true
                }
                if b >= 0x41 && b <= 0x5A {
                    b &+= 0x20
                }
            }
            out.append(b)
        }
        guard segments == 2 else { return nil }
        return String(decoding: out, as: UTF8.self)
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

/// A worker spawned inside a harness-agnostic Morph Swarm.
public struct CodeSwarmWorker: Codable, Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let threadId: String
    public let model: String?
    public let effort: String?
    public let workspace: String
    public let worktreePath: String?
    public let branch: String?
    public let status: String
    public let brief: String?
    public let latestSummary: String?
    public let createdAt: String?
    public let updatedAt: String?

    public var isWorking: Bool { status == "working" }
    public var isKilled: Bool { status == "killed" }
    public var isFailed: Bool { status == "failed" }
}

/// A single message posted on a Swarm's shared message board.
public struct CodeSwarmMessage: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let from: String
    public let mentions: [String]?
    public let body: String
    public let timestamp: String
}

/// Live snapshot of a coordinator thread's Morph Swarm roster and shared board.
public struct CodeSwarmState: Codable, Sendable, Equatable {
    public let threadId: String
    public let memberId: String?
    public let title: String?
    public let goal: String?
    public let workers: [CodeSwarmWorker]
    public let board: [CodeSwarmMessage]
    public let createdAt: String?
    public let updatedAt: String?

    public var activeWorkers: [CodeSwarmWorker] {
        workers.filter { !$0.isKilled }
    }

    public var workingCount: Int {
        workers.filter(\.isWorking).count
    }
}

/// Explains why a thread was surfaced in the Review queue.
public enum CodeThreadReviewReason: String, Codable, Sendable, Equatable {
    case scheduledRun = "scheduled_run"
    case snoozeWakeup = "snooze_wakeup"
    case snoozeExpired = "snooze_expired"
    /// The thread asked for approval, asked a question or failed while snoozed, so its snooze ended early.
    case snoozeInterrupted = "snooze_interrupted"
}

public struct CodeThread: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let projectId: String
    public let memberId: String
    public var title: String
    public var model: String
    public let provider: String
    public let executionTarget: CodeExecutionTarget
    public var accessMode: CodeAccessMode?
    public var reasoningEffort: CodeReasoningEffort?
    public let branch: String?
    public let baseBranch: String?
    public let worktreePath: String?
    public let status: String
    public var pinned: Bool?
    public let routedAccountId: String?
    public let routedAccountLabel: String?
    public var usage: CodeTokenUsage?
    /// The scheduled task that started this thread for one of its runs. Such threads live in 예약됨.
    public let scheduleId: String?
    public var unreadCount: Int
    /// Requests sent while a turn ran, waiting to run in order once it ends.
    public var queue: [CodeQueuedPrompt]?
    /// When the member put the thread away. Nil for a thread in the list.
    public var archivedAt: String?
    /// When the thread was marked settled (done for now).
    public var settledAt: String?
    /// ISO-8601 timestamp until which the thread is snoozed.
    public var snoozedUntil: String?
    /// Bound schedule ID that will wake this thread when it runs (or fails).
    public var snoozedScheduleId: String?
    /// ISO-8601 timestamp when this thread entered the Review queue; nil when not pending review.
    public var reviewRequestedAt: String?
    /// Reason this thread entered Review (`scheduled_run`, `snooze_wakeup`, `snooze_expired`, `snooze_interrupted`).
    public var reviewReason: String?
    /// Schedule ID that triggered this Review entry, if any.
    public var reviewScheduleId: String?
    /// ScheduleRun ID that triggered this Review entry, if any.
    public var reviewRunId: String?
    /// Parent thread id when this thread was delegated as a child task, forked from a side chat, or is a side chat.
    public let parentThreadId: String?
    /// Tool call id on the parent turn that spawned this subagent thread.
    public let parentToolCallId: String?
    /// Role name of this subagent thread (e.g. "UI Profiler", "Researcher").
    public let subagentRole: String?
    /// "side" for a side chat, "subagent" for a read-only subagent thread; both stay out of regular thread lists.
    public let kind: String?
    /// Pull requests linked to this thread.
    public var linkedPRs: [CodeLinkedPR]?
    /// Issues linked to this thread.
    public var linkedIssues: [CodeLinkedIssue]?
    /// The request the member is likely to send next, suggested after the last turn answered. The empty composer shows
    /// it greyed out and Tab fills it in.
    public var nextPrompt: String?
    /// Per-thread memory override (`inherit` | `read_only` | `team_only` | `off`).
    public var memoryMode: CodeMemoryMode?
    /// Estimated token count of the session-fixed `<morph_memory>` snapshot injected at thread start.
    public var memoryTokens: Int?
    /// Estimated token count of shared team memory injected at thread start.
    public var sharedMemoryTokens: Int?
    /// Estimated token count of personal memory injected at thread start.
    public var personalMemoryTokens: Int?
    /// ISO-8601 timestamp when the thread's injected memory snapshot was last refreshed.
    public var memoryUpdatedAt: String?
    /// The persistent `/goal` objective (ENG-7625). Nil when the thread has none or the daemon predates goals.
    public var goal: CodeThreadGoal?
    /// The thread's worktrees in the project's sibling repositories (ENG-7636). `nil` when none.
    public var additionalWorktrees: [CodeThreadWorktree]? = nil
    public let createdAt: String
    public let updatedAt: String
    /// In-place conversation updates that do not affect thread recency; absent on older daemons.
    public let messageRevision: UInt64?

    public struct MessageVersion: Equatable, Sendable {
        public let updatedAt: String
        public let revision: UInt64?
    }

    public var messageVersion: MessageVersion {
        MessageVersion(updatedAt: updatedAt, revision: messageRevision)
    }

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
        case snoozedScheduleId
        case reviewRequestedAt
        case reviewReason
        case reviewScheduleId
        case reviewRunId
        case parentThreadId
        case parentToolCallId
        case subagentRole
        case kind
        case linkedPRs = "linkedPrs"
        case linkedIssues
        case nextPrompt
        case memoryMode
        case memoryTokens
        case sharedMemoryTokens
        case personalMemoryTokens
        case memoryUpdatedAt
        case goal
        case additionalWorktrees
        case createdAt
        case updatedAt
        case messageRevision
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
        snoozedScheduleId: String? = nil,
        reviewRequestedAt: String? = nil,
        reviewReason: String? = nil,
        reviewScheduleId: String? = nil,
        reviewRunId: String? = nil,
        parentThreadId: String? = nil,
        parentToolCallId: String? = nil,
        subagentRole: String? = nil,
        linkedPRs: [CodeLinkedPR]? = nil,
        linkedIssues: [CodeLinkedIssue]? = nil,
        nextPrompt: String? = nil,
        memoryMode: CodeMemoryMode? = nil,
        memoryTokens: Int? = nil,
        sharedMemoryTokens: Int? = nil,
        personalMemoryTokens: Int? = nil,
        memoryUpdatedAt: String? = nil,
        kind: String? = nil,
        goal: CodeThreadGoal? = nil,
        messageRevision: UInt64? = nil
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
        self.snoozedScheduleId = snoozedScheduleId
        self.reviewRequestedAt = reviewRequestedAt
        self.reviewReason = reviewReason
        self.reviewScheduleId = reviewScheduleId
        self.reviewRunId = reviewRunId
        self.parentThreadId = parentThreadId
        self.parentToolCallId = parentToolCallId
        self.subagentRole = subagentRole
        self.kind = kind
        self.linkedPRs = linkedPRs
        self.linkedIssues = linkedIssues
        self.nextPrompt = nextPrompt
        self.memoryMode = memoryMode
        self.memoryTokens = memoryTokens
        self.sharedMemoryTokens = sharedMemoryTokens
        self.personalMemoryTokens = personalMemoryTokens
        self.memoryUpdatedAt = memoryUpdatedAt
        self.goal = goal
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.messageRevision = messageRevision
    }

    /// Creates an optimistic local copy with updated mutable fields while preserving every other field on `self`.
    public func withOptimistic(
        title newTitle: String? = nil,
        model newModel: String? = nil,
        reasoningEffort newEffort: CodeReasoningEffort? = nil,
        accessMode newAccessMode: CodeAccessMode? = nil,
        queue newQueue: [CodeQueuedPrompt]?? = nil
    ) -> CodeThread {
        var copy = self
        if let newTitle { copy.title = newTitle }
        if let newModel { copy.model = newModel }
        if let newEffort { copy.reasoningEffort = newEffort }
        if let newAccessMode { copy.accessMode = newAccessMode }
        if let newQueue { copy.queue = newQueue }
        return copy
    }

    public var isPinned: Bool {
        pinned == true
    }

    /// A side chat lives in its parent's side panel, never in thread lists, search or notifications.
    public var isSideChat: Bool {
        kind == "side"
    }

    /// A subagent thread records one delegated worker's read-only timeline for the right inspector panel.
    public var isSubagent: Bool {
        kind == "subagent"
    }

    /// Auxiliary child threads excluded from regular thread lists, search, archive, and notifications.
    public var isHiddenChild: Bool {
        isSideChat || isSubagent
    }

    public var isArchived: Bool {
        guard let archivedAt else { return false }
        return archivedAt.hasNonWhitespaceContent
    }

    public var isSettled: Bool {
        guard let settledAt else { return false }
        return settledAt.hasNonWhitespaceContent
    }

    /// Unified archive state: treats both explicit `archivedAt` and legacy `settledAt` as archived.
    public var isEffectivelyArchived: Bool {
        isArchived || isSettled
    }

    /// Timestamp when the thread was archived or settled, for ordering the archive sheet newest-first.
    public var archiveTimestamp: String? {
        if let archivedAt, archivedAt.hasNonWhitespaceContent {
            return archivedAt
        }
        if let settledAt, settledAt.hasNonWhitespaceContent {
            return settledAt
        }
        return nil
    }

    /// Parsed snooze expiration date, using a thread-safe cached ISO-8601 formatter instead of allocating per render.
    public var snoozedUntilDate: Date? {
        guard let snoozedUntil, snoozedUntil.hasNonWhitespaceContent else {
            return nil
        }
        return Self.parseISO8601(snoozedUntil.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Whether this thread is currently snoozed until a linked schedule fires.
    public var isScheduleSnoozed: Bool {
        guard let snoozedScheduleId else { return false }
        return snoozedScheduleId.hasNonWhitespaceContent
    }

    /// Whether this thread is snoozed purely by a timer rather than waiting on a scheduled execution.
    public func isPureTimeSnoozed(now: Date = Date(), activeScheduleIds: Set<String>? = nil) -> Bool {
        !isScheduleSnoozed && isSnoozed(now: now, activeScheduleIds: activeScheduleIds)
    }

    /// Parsed Review reason when this thread is awaiting review.
    public var parsedReviewReason: CodeThreadReviewReason? {
        guard let reviewReason, reviewReason.hasNonWhitespaceContent else {
            return nil
        }
        return CodeThreadReviewReason(rawValue: reviewReason.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Whether this thread is surfaced in the Review queue (not archived and has a review timestamp).
    public var isNeedsReview: Bool {
        guard !isEffectivelyArchived else { return false }
        guard let reviewRequestedAt else { return false }
        return reviewRequestedAt.hasNonWhitespaceContent
    }

    public func isSnoozed(now: Date = Date(), activeScheduleIds: Set<String>? = nil) -> Bool {
        if let snoozedScheduleId, snoozedScheduleId.hasNonWhitespaceContent {
            if let activeScheduleIds {
                return activeScheduleIds.contains(snoozedScheduleId.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return true
        }
        guard let snoozedUntil, snoozedUntil.hasNonWhitespaceContent else {
            return false
        }
        if let date = Self.parseISO8601(snoozedUntil.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return date > now
        }
        return true
    }

    public var isSnoozed: Bool {
        isSnoozed(now: Date(), activeScheduleIds: nil)
    }

    /// Whether the thread belongs in the active sidebar/triage view (not archived/settled and not snoozed).
    public func isActiveForTriage(now: Date = Date(), activeScheduleIds: Set<String>? = nil) -> Bool {
        !isEffectivelyArchived && !isSnoozed(now: now, activeScheduleIds: activeScheduleIds)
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
    /// The passages the member quoted with the request.
    public let quotes: [CodeQuote.Wire]?
    /// Target model chosen when queueing this request, if different or explicit.
    public let model: String?
    public let createdAt: String

    public init(
        id: String,
        prompt: String,
        images: [CodeQueuedImage]? = nil,
        quotes: [CodeQuote.Wire]? = nil,
        model: String? = nil,
        createdAt: String
    ) {
        self.id = id
        self.prompt = prompt
        self.images = images
        self.quotes = quotes
        self.model = model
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
        case .custom: return L("Custom__v2")
        case .request: return L("First Prompt")
        }
    }

    /// What a title in this style looks like, for the settings row.
    public var example: String {
        switch self {
        case .summary: return L("e.g., Fix login bug, [ENG-6911] Fix Mac delete 404")
        case .bracket: return L("e.g. [Billing] Add webhook retries")
        case .custom: return L("Formats titles with your template or style instruction")
        case .request: return L("Uses the start of your first prompt as-is")
        }
    }
}

/// Pure rules for validating and syncing the member's custom thread title format draft.
public enum CodeTitleFormatPolicy {
    /// Returns a trimmed non-empty format, or nil when the input is blank.
    public static func normalized(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Returns true when the text field's draft should be replaced with a newly saved format.
    /// Avoids clobbering active edits such as trailing spaces when the trimmed value already matches.
    public static func shouldSyncDraft(_ draft: String, toSaved saved: String) -> Bool {
        draft.trimmingCharacters(in: .whitespacesAndNewlines) != saved
    }
}

/// Pure rules for syncing the member's thread title auto-refresh switch between this device and the Cloud and Mac
/// `morphcode` daemons, which keep it in the member's harness settings (ENG-7756).
public enum CodeTitleAutoRefreshSync {
    /// The value to take from a daemon's state, or nil to keep `current`. A daemon that never saved the switch sends
    /// none, and a switch the member just flipped here keeps its value until the Cloud saves it.
    public static func adoptedValue(current: Bool, remote: Bool?, hasUnsavedLocalChange: Bool) -> Bool? {
        guard !hasUnsavedLocalChange, let remote, remote != current else { return nil }
        return remote
    }

    /// Whether to save `value` on a daemon whose state says `daemonValue` (nil: never saved, so on). A value already
    /// sent to that daemon is not sent again, so a daemon too old to keep the switch is not asked on every refresh.
    public static func needsPush(value: Bool, daemonValue: Bool?, lastPushed: Bool?) -> Bool {
        (daemonValue ?? true) != value && lastPushed != value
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

public struct CodeToolPreview: Codable, Sendable, Equatable {
    public let title: String
    public let url: String?
    public let text: String?

    public init(title: String, url: String? = nil, text: String? = nil) {
        self.title = title
        self.url = url
        self.text = text
    }

    public var sourceURL: URL? {
        guard let url, let link = URL(string: url), let host = link.host, !host.isEmpty,
              link.user == nil, link.password == nil else { return nil }
        switch link.scheme?.lowercased() {
        case "http", "https": return link
        case "morph" where host == "space" && link.port == nil && link.path.count > 1: return link
        default: return nil
        }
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
    public let subagentThreadId: String?
    public let subagentModel: String?
    public let subagentEffort: CodeReasoningEffort?
    /// The service the step reached, such as `github` or `figma`, so the step wears its logo.
    public let toolProvider: String?
    public let toolPreview: [CodeToolPreview]?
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
    public let sourceUrl: String?
    public let imageWidth: Int?
    public let imageHeight: Int?
    public let liveViewUrl: String?
    public let browserProfile: String?
    public let approvalId: String?
    public let actionKind: String?
    public let allowThreadAllowed: Bool?
    public let requiresVaultPasscode: Bool?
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
    /// Structured mid-turn model switch metadata (`kind == "model_switch"`).
    public let modelSwitch: CodeModelSwitchMeta?
    /// The message a quoted passage came from (`kind == "quote"`).
    public let sourceMessageId: String?
    /// Where a quoted passage came from, such as `answer` or `note` (`kind == "quote"`).
    public let sourceKind: String?
    /// Turn block ID when a quoted passage came from a specific note block (`kind == "quote"`).
    public let sourceBlockId: String?
    /// Prose segment ID within the source Markdown view (`kind == "quote"`).
    public let sourceSegmentId: Int?
    /// UTF-16 start offset within the source prose segment (`kind == "quote"`).
    public let sourceUtf16Start: Int?
    /// UTF-16 length within the source prose segment (`kind == "quote"`).
    public let sourceUtf16Length: Int?
    /// The passages the member quoted with a message sent into the turn (`kind == "user_input"`).
    public let quotes: [CodeTurnBlock]?

    /// Approximate in-memory footprint used for byte-budgeted RAM cache eviction.
    public var estimatedMemoryBytes: Int {
        var bytes = 256
        if let title { bytes += title.utf8.count }
        if let content { bytes += content.utf8.count }
        if let command { bytes += command.utf8.count }
        if let stdout { bytes += stdout.utf8.count }
        if let stderr { bytes += stderr.utf8.count }
        if let diff { bytes += diff.utf8.count }
        if let html { bytes += html.utf8.count }
        if let subagentSummary { bytes += subagentSummary.utf8.count }
        for item in toolPreview ?? [] {
            bytes += item.title.utf8.count + (item.url?.utf8.count ?? 0) + (item.text?.utf8.count ?? 0)
        }
        if let images {
            for img in images { bytes += img.estimatedMemoryBytes }
        }
        if let quotes {
            for q in quotes { bytes += q.estimatedMemoryBytes }
        }
        return bytes
    }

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
        subagentThreadId: String? = nil,
        subagentModel: String? = nil,
        subagentEffort: CodeReasoningEffort? = nil,
        toolProvider: String? = nil,
        toolPreview: [CodeToolPreview]? = nil,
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
        sourceUrl: String? = nil,
        imageWidth: Int? = nil,
        imageHeight: Int? = nil,
        liveViewUrl: String? = nil,
        browserProfile: String? = nil,
        approvalId: String? = nil,
        actionKind: String? = nil,
        allowThreadAllowed: Bool? = nil,
        requiresVaultPasscode: Bool? = nil,
        questionId: String? = nil,
        questions: [CodeQuestionItem]? = nil,
        questionAnswers: [String: [String]]? = nil,
        images: [CodeTurnBlock]? = nil,
        html: String? = nil,
        previewTitle: String? = nil,
        previewHeight: Int? = nil,
        secretLabel: String? = nil,
        secretReason: String? = nil,
        compaction: CodeCompactionMeta? = nil,
        modelSwitch: CodeModelSwitchMeta? = nil,
        sourceMessageId: String? = nil,
        sourceKind: String? = nil,
        sourceBlockId: String? = nil,
        sourceSegmentId: Int? = nil,
        sourceUtf16Start: Int? = nil,
        sourceUtf16Length: Int? = nil,
        quotes: [CodeTurnBlock]? = nil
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
        self.subagentThreadId = subagentThreadId
        self.subagentModel = subagentModel
        self.subagentEffort = subagentEffort
        self.toolProvider = toolProvider
        self.toolPreview = toolPreview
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
        self.sourceUrl = sourceUrl
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.liveViewUrl = liveViewUrl
        self.browserProfile = browserProfile
        self.approvalId = approvalId
        self.actionKind = actionKind
        self.allowThreadAllowed = allowThreadAllowed
        self.requiresVaultPasscode = requiresVaultPasscode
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
        self.modelSwitch = modelSwitch
        self.sourceMessageId = sourceMessageId
        self.sourceKind = sourceKind
        self.sourceBlockId = sourceBlockId
        self.sourceSegmentId = sourceSegmentId
        self.sourceUtf16Start = sourceUtf16Start
        self.sourceUtf16Length = sourceUtf16Length
        self.quotes = quotes
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, title, content, status, toolName, toolCallId, parentToolCallId
        case toolKind, subagentRole, subagentStatus, subagentSummary, subagentThreadId, subagentModel, subagentEffort, toolProvider
        case toolPreview
        case command, stdout, stderr, exitCode, diff
        case artifactId, artifactKind, mimeType, filePath, imageUrl, sourceUrl, imageWidth, imageHeight, liveViewUrl, browserProfile
        case approvalId, actionKind, allowThreadAllowed, requiresVaultPasscode
        case questionId, questions, questionAnswers, images
        case html, previewTitle, previewHeight, height
        case secretLabel, secretReason, compaction, modelSwitch
        case sourceMessageId, sourceKind, sourceBlockId, sourceSegmentId, sourceUtf16Start, sourceUtf16Length, quotes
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
        self.subagentThreadId = try c.decodeIfPresent(String.self, forKey: .subagentThreadId)
        self.subagentModel = try c.decodeIfPresent(String.self, forKey: .subagentModel)
        self.subagentEffort = try c.decodeIfPresent(CodeReasoningEffort.self, forKey: .subagentEffort)
        self.toolProvider = try c.decodeIfPresent(String.self, forKey: .toolProvider)
        self.toolPreview = try c.decodeIfPresent([CodeToolPreview].self, forKey: .toolPreview)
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
        self.sourceUrl = try c.decodeIfPresent(String.self, forKey: .sourceUrl)
        self.imageWidth = try c.decodeIfPresent(Int.self, forKey: .imageWidth)
        self.imageHeight = try c.decodeIfPresent(Int.self, forKey: .imageHeight)
        self.liveViewUrl = try c.decodeIfPresent(String.self, forKey: .liveViewUrl)
        self.browserProfile = try c.decodeIfPresent(String.self, forKey: .browserProfile)
        self.approvalId = try c.decodeIfPresent(String.self, forKey: .approvalId)
        self.actionKind = try c.decodeIfPresent(String.self, forKey: .actionKind)
        self.allowThreadAllowed = try c.decodeIfPresent(Bool.self, forKey: .allowThreadAllowed)
        self.requiresVaultPasscode = try c.decodeIfPresent(Bool.self, forKey: .requiresVaultPasscode)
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
        self.modelSwitch = try c.decodeIfPresent(CodeModelSwitchMeta.self, forKey: .modelSwitch)
        self.sourceMessageId = try c.decodeIfPresent(String.self, forKey: .sourceMessageId)
        self.sourceKind = try c.decodeIfPresent(String.self, forKey: .sourceKind)
        self.sourceBlockId = try c.decodeIfPresent(String.self, forKey: .sourceBlockId)
        self.sourceSegmentId = try c.decodeIfPresent(Int.self, forKey: .sourceSegmentId)
        self.sourceUtf16Start = try c.decodeIfPresent(Int.self, forKey: .sourceUtf16Start)
        self.sourceUtf16Length = try c.decodeIfPresent(Int.self, forKey: .sourceUtf16Length)
        self.quotes = try c.decodeIfPresent([CodeTurnBlock].self, forKey: .quotes)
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
        try c.encodeIfPresent(subagentThreadId, forKey: .subagentThreadId)
        try c.encodeIfPresent(subagentModel, forKey: .subagentModel)
        try c.encodeIfPresent(subagentEffort, forKey: .subagentEffort)
        try c.encodeIfPresent(toolProvider, forKey: .toolProvider)
        try c.encodeIfPresent(toolPreview, forKey: .toolPreview)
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
        try c.encodeIfPresent(sourceUrl, forKey: .sourceUrl)
        try c.encodeIfPresent(imageWidth, forKey: .imageWidth)
        try c.encodeIfPresent(imageHeight, forKey: .imageHeight)
        try c.encodeIfPresent(liveViewUrl, forKey: .liveViewUrl)
        try c.encodeIfPresent(browserProfile, forKey: .browserProfile)
        try c.encodeIfPresent(approvalId, forKey: .approvalId)
        try c.encodeIfPresent(actionKind, forKey: .actionKind)
        try c.encodeIfPresent(allowThreadAllowed, forKey: .allowThreadAllowed)
        try c.encodeIfPresent(requiresVaultPasscode, forKey: .requiresVaultPasscode)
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
        try c.encodeIfPresent(modelSwitch, forKey: .modelSwitch)
        try c.encodeIfPresent(sourceMessageId, forKey: .sourceMessageId)
        try c.encodeIfPresent(sourceKind, forKey: .sourceKind)
        try c.encodeIfPresent(sourceBlockId, forKey: .sourceBlockId)
        try c.encodeIfPresent(sourceSegmentId, forKey: .sourceSegmentId)
        try c.encodeIfPresent(sourceUtf16Start, forKey: .sourceUtf16Start)
        try c.encodeIfPresent(sourceUtf16Length, forKey: .sourceUtf16Length)
        try c.encodeIfPresent(quotes, forKey: .quotes)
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
    /// The threads, pull requests, projects and models the member referenced with the request. Messages from a
    /// daemon that predates references have none.
    public let references: [CodeContextReference]?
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

    /// Whether this reply closed a turn that the member stopped or that failed, as the server words it.
    public var isInterruptedTurn: Bool {
        guard role == "assistant" else { return false }
        return content == "작업을 중지했습니다."
            || content == "Task stopped."
            || content.hasPrefix("작업이 실패했습니다.")
            || content.hasPrefix("Task failed.")
            || content.hasPrefix("Task failed:")
    }

    /// Approximate in-memory string/struct footprint used for byte-budgeted RAM cache eviction.
    public var estimatedMemoryBytes: Int {
        var bytes = 256 + content.utf8.count
        if let blocks {
            for block in blocks {
                bytes += block.estimatedMemoryBytes
            }
        }
        if let fileChanges {
            for fc in fileChanges {
                bytes += 96 + fc.path.utf8.count
            }
        }
        return bytes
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
        references: [CodeContextReference]? = nil,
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
        self.references = references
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
    public let requiresVaultPasscode: Bool?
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
        requiresVaultPasscode: Bool? = nil,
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
        self.requiresVaultPasscode = requiresVaultPasscode
        self.status = status
        self.decisionReason = decisionReason
        self.targetAccessMode = targetAccessMode
        self.clearContext = clearContext
        self.decidedBy = decidedBy
        self.decidedAt = decidedAt
        self.createdAt = createdAt
    }
}

extension Sequence where Element == CodeApproval {
    /// Approvals still waiting in threads the member can open. Archived or hidden threads' approvals are left out,
    /// since their cards show nowhere the member looks.
    public func pendingCount(inThreads threadIds: Set<String>) -> Int {
        reduce(0) { $0 + ($1.status == "pending" && threadIds.contains($1.threadId) ? 1 : 0) }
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

    private enum CodingKeys: String, CodingKey {
        case value, label, description
    }

    /// Older `morphcode` `ask_user` cards sent label-only options with an empty value.
    /// Fall back to the label so options keep distinct identities and answers stay readable.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let label = try c.decode(String.self, forKey: .label)
        let rawValue = try c.decodeIfPresent(String.self, forKey: .value) ?? ""
        self.value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? label : rawValue
        self.label = label
        self.description = try c.decodeIfPresent(String.self, forKey: .description)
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
    /// Attachment summaries (no `dataBase64`) the user sent with the answer.
    public var attachments: [CodeQuestionAttachment]? = nil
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
    public let contentHash: String?
    public let sourceUrl: String?
    public let imageWidth: Int?
    public let imageHeight: Int?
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
    public let preferDrain: Bool?
    public let lastWarmupAt: String?
    public let pinned: Bool?
    public let healthy: Bool
    public let needsReauth: Bool?
    public let proxyDuplicate: Bool?
    public let cooldownUntil: String?
    public let lastError: String?
    /// Quota window ("5h" or "7d") that excluded this account from routing when not in cooldown.
    public let cutoffWindow: String?
    /// Used-percentage threshold that triggered the quota cutoff (e.g. 60, 80, 90, 98, 99, 100).
    public let cutoffLimitPct: Double?
    /// Whether the provider holds the account until its owner passes an identity check, as Google does with
    /// "Verify your account" for Antigravity. Routing skips the account until a usage check passes again.
    public let needsVerification: Bool?
    /// The page the provider named for the identity check. Nil when it named none.
    public let verificationUrl: String?
    /// The source an account was mirrored or synced from, such as "cloud:aaron" or "maclogin:aaron@mac".
    /// The originating daemon renews its token. Nil for an account signed in to this Morph Code daemon directly.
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
        preferDrain: Bool? = nil,
        lastWarmupAt: String? = nil,
        pinned: Bool? = nil,
        healthy: Bool = true,
        needsReauth: Bool? = nil,
        proxyDuplicate: Bool? = nil,
        cooldownUntil: String? = nil,
        lastError: String? = nil,
        cutoffWindow: String? = nil,
        cutoffLimitPct: Double? = nil,
        needsVerification: Bool? = nil,
        verificationUrl: String? = nil,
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
        self.preferDrain = preferDrain
        self.lastWarmupAt = lastWarmupAt
        self.pinned = pinned
        self.healthy = healthy
        self.needsReauth = needsReauth
        self.proxyDuplicate = proxyDuplicate
        self.cooldownUntil = cooldownUntil
        self.lastError = lastError
        self.cutoffWindow = cutoffWindow
        self.cutoffLimitPct = cutoffLimitPct
        self.needsVerification = needsVerification
        self.verificationUrl = verificationUrl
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
    public let clockWarmupEnabled: Bool?
}

public struct CodeClockWarmupResult: Codable, Sendable, Equatable {
    public let accountId: String
    public let provider: String
    public let reason: String
    public let model: String?
    public let ok: Bool
    public let error: String?
}

public struct CodeClockWarmupResponse: Codable, Sendable, Equatable {
    public let clockWarmupEnabled: Bool
    public let results: [CodeClockWarmupResult]?
    public let accounts: [CodeAccountView]?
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

/// What one account pool changed during a sync or cloud mirror pass.
public struct CodeAccountSyncResult: Codable, Sendable, Equatable {
    public let added: [String]
    public let updated: [String]
    public let removed: [String]
    public let unchanged: Int
    /// Accounts the pool already holds through their own sign-in, which the sync leaves alone.
    public let skipped: [CodeAccountSyncSkip]?

    public var changedAnything: Bool { !(added.isEmpty && updated.isEmpty && removed.isEmpty) }
}

public struct CodeAccountSyncSkip: Codable, Sendable, Equatable {
    public let provider: String
    public let email: String
    public let reason: String
}

/// The Mac bridge's answer to a cloud account sync: the change to its copy of the cloud pool, the Gemini accounts
/// signed in on this Mac that it uploaded to the cloud, and the ones it could not upload.
public struct CloudAccountMirrorResponse: Codable, Sendable, Equatable {
    public let local: CodeAccountSyncResult
    public let uploaded: [String]
    public let uploadSkipped: [CodeAccountSyncSkip]?
    public let uploadErrors: [String]?
}

public struct CodeDirectAccess: Codable, Sendable, Equatable {
    public let baseUrl: String
    public let token: String
    public let expiresAt: String

    public init(baseUrl: String, token: String, expiresAt: String) {
        self.baseUrl = baseUrl
        self.token = token
        self.expiresAt = expiresAt
    }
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
    public let clockWarmupEnabled: Bool?
    public let availableModels: [CodeModelOption]?
    public let directAccess: CodeDirectAccess?
    /// Scheduled tasks; servers older than ENG-6879 do not send them.
    public let schedules: [CodeSchedule]?
    /// What the daemon takes beyond the base API, such as `quotes`; older daemons send none.
    public let capabilities: [String]?
    /// Member-scoped default model and per-engine effort preferences synced across devices.
    public let composerDefaults: CodeComposerDefaults?
    /// The member's thread title auto-refresh switch, once saved on this daemon; nil means never saved (on).
    public let titleAutoRefresh: Bool?

    public init(
        memberId: String,
        memberOsUser: String? = nil,
        hostRuntime: String? = nil,
        daemonVersion: String? = nil,
        projects: [CodeProject],
        threads: [CodeThread],
        approvals: [CodeApproval],
        questions: [CodeUserQuestion]? = nil,
        approvalRules: [CodeApprovalRule]? = nil,
        artifacts: [CodeArtifact],
        plugins: [CodePluginConnection],
        accounts: [CodeAccountView],
        clockWarmupEnabled: Bool? = nil,
        availableModels: [CodeModelOption]? = nil,
        directAccess: CodeDirectAccess? = nil,
        schedules: [CodeSchedule]? = nil,
        capabilities: [String]? = nil,
        composerDefaults: CodeComposerDefaults? = nil,
        titleAutoRefresh: Bool? = nil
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
        self.clockWarmupEnabled = clockWarmupEnabled
        self.availableModels = availableModels
        self.directAccess = directAccess
        self.schedules = schedules
        self.capabilities = capabilities
        self.composerDefaults = composerDefaults
        self.titleAutoRefresh = titleAutoRefresh
    }

    /// Whether the daemon behind this workspace takes the passages a request quotes.
    public var takesQuotes: Bool {
        capabilities?.contains("quotes") == true
    }

    /// Whether the daemon behind this workspace takes the threads, pull requests, projects and models a request
    /// references as their own field. An older daemon gets them written into the prompt (`CodeContextReference.inlined`).
    public var takesReferences: Bool {
        capabilities?.contains(CodeContextReference.daemonCapability) == true
    }

    /// Whether the daemon behind this workspace runs checkpointed workflows and general webhooks (`/v1/code/workflows`).
    public var takesWorkflows: Bool {
        capabilities?.contains("workflows") == true
    }

    /// Whether the daemon behind this workspace takes `inputSource` (e.g. `"voice"`) natively.
    public var takesVoiceInput: Bool {
        capabilities?.contains(VoiceInputHint.daemonCapability) == true
    }

    /// The workspace with a thread as its server sent it last: in its place, or first when it is new and
    /// `insertIfMissing` is true. Pass `insertIfMissing: false` when rolling back optimistic mutations so deleted
    /// or cross-host threads are never resurrected.
    public func replacingThread(_ thread: CodeThread, insertIfMissing: Bool = true) -> MorphCodeStateSnapshot {
        var threads = self.threads
        if let index = threads.firstIndex(where: { $0.id == thread.id }) {
            threads[index] = thread
        } else if insertIfMissing {
            threads.insert(thread, at: 0)
        } else {
            return self
        }
        return changing(threads: threads)
    }

    /// Returns a copy of this workspace snapshot with its thread list replaced while preserving all other fields.
    public func replacingThreads(_ threads: [CodeThread]) -> MorphCodeStateSnapshot {
        changing(threads: threads)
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
            clockWarmupEnabled: clockWarmupEnabled,
            availableModels: availableModels,
            directAccess: directAccess,
            schedules: schedules ?? self.schedules,
            capabilities: capabilities,
            composerDefaults: composerDefaults,
            titleAutoRefresh: titleAutoRefresh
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
    public let hunkProof: String?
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
    /// The source thread was running, so the fork left the running turn's request and its work out. Older servers
    /// leave it out.
    public let excludedRunningTurn: Bool?

    public init(thread: CodeThread, messages: [CodeMessage], nativeFork: Bool? = nil, excludedRunningTurn: Bool? = nil) {
        self.thread = thread
        self.messages = messages
        self.nativeFork = nativeFork
        self.excludedRunningTurn = excludedRunningTurn
    }
}

/// Where a thread can branch while a turn runs on it. A branch copies the finished conversation, so the running
/// request and everything stored after it are no point to branch at, as the server refuses them
/// (`message_in_running_turn`).
public enum CodeBranchPoint {
    /// The ids of `messages` that belong to the running turn: its stored request, `runningRequestId` when known or
    /// otherwise the latest request, and every message after it. `requestPending` is a request the server has not
    /// stored yet, which leaves every stored message finished.
    public static func unfinishedMessageIds(
        in messages: [CodeMessage],
        isRunning: Bool,
        runningRequestId: String?,
        requestPending: Bool
    ) -> Set<String> {
        guard isRunning else { return [] }
        if let runningRequestId, let at = messages.firstIndex(where: { $0.id == runningRequestId }) {
            return Set(messages[at...].map(\.id))
        }
        guard !requestPending, let at = messages.lastIndex(where: { $0.role == "user" }) else { return [] }
        return Set(messages[at...].map(\.id))
    }
}

public struct CodeCompactThreadResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let summary: String?
    public let thread: CodeThread?
    public let usage: CodeTokenUsage?
}

/// Branch comparisons and commit lists belong to a worktree, not just its project.
public struct CodeGitHistoryScope: Hashable, Sendable {
    public let projectId: String
    public let threadId: String?
    public let base: String?

    public init(projectId: String, threadId: String?, base: String? = nil) {
        self.projectId = projectId
        self.threadId = threadId
        self.base = base
    }
}
public struct CodeGitCheckRun: Codable, Sendable, Identifiable, Equatable {
    public var id: String { name }
    public let name: String
    public let status: String
    public let conclusion: String
    public let url: String?
    public let runId: Int64?

    public func matchesLog(_ response: CodeGitCILogResponse) -> Bool {
        response.ok && response.check == name && (runId == nil || response.runId == runId)
    }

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

public enum CodeSkillValidation {
    public static let reservedSlugs: Set<String> = ["sync", "team"]

    public static func isValidSlug(_ raw: String) -> Bool {
        let slug = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !slug.isEmpty, slug.count <= 64, !reservedSlugs.contains(slug) else { return false }
        var scalars = slug.unicodeScalars.makeIterator()
        guard let first = scalars.next(), isLowerAlphaNum(first) else { return false }
        while let scalar = scalars.next() {
            guard isLowerAlphaNum(scalar) || scalar == "-" else { return false }
        }
        return true
    }

    public static func normalizeSlug(_ raw: String) -> String {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out = ""
        var prevHyphen = false
        for scalar in lowered.unicodeScalars {
            if isLowerAlphaNum(scalar) {
                out.unicodeScalars.append(scalar)
                prevHyphen = false
            } else if scalar == "-" || scalar == "_" || scalar == " " || scalar == "." {
                if !out.isEmpty && !prevHyphen {
                    out.append("-")
                    prevHyphen = true
                }
            }
        }
        while out.hasSuffix("-") {
            out.removeLast()
        }
        if out.count > 64 {
            out = String(out.prefix(64))
            while out.hasSuffix("-") {
                out.removeLast()
            }
        }
        return out
    }

    /// Resolves a collision-free slug when copying a teammate's skill into the caller's account.
    /// Keeps `baseSlug` when available; otherwise appends `-<ownerMemberId>` (and `-2`, `-3`, … if needed)
    /// while staying within the 64-character slug limit.
    public static func resolveCopySlug(
        baseSlug: String,
        ownerMemberId: String,
        existingSlugs: Set<String>
    ) -> String {
        let normalizedBase = normalizeSlug(baseSlug)
        let base = normalizedBase.isEmpty ? "custom-skill" : normalizedBase
        if !reservedSlugs.contains(base) && !existingSlugs.contains(base) && isValidSlug(base) {
            return base
        }

        let normalizedOwner = normalizeSlug(ownerMemberId)
        let ownerSuffix = normalizedOwner.isEmpty ? "copy" : normalizedOwner
        let withOwner = joinWithMaxLength(base: base, suffix: ownerSuffix, maxLength: 64)
        if !reservedSlugs.contains(withOwner) && !existingSlugs.contains(withOwner) && isValidSlug(withOwner) {
            return withOwner
        }

        var counter = 2
        while counter < 10_000 {
            let numbered = joinWithMaxLength(base: base, suffix: "\(ownerSuffix)-\(counter)", maxLength: 64)
            if !reservedSlugs.contains(numbered) && !existingSlugs.contains(numbered) && isValidSlug(numbered) {
                return numbered
            }
            counter += 1
        }
        return joinWithMaxLength(base: base, suffix: "copy", maxLength: 64)
    }

    private static func joinWithMaxLength(base: String, suffix: String, maxLength: Int) -> String {
        let cleanSuffix = String(suffix.prefix(max(1, maxLength - 2)))
        let suffixPart = "-\(cleanSuffix)"
        let maxBaseLen = max(1, maxLength - suffixPart.count)
        var trimmedBase = String(base.prefix(maxBaseLen))
        while trimmedBase.hasSuffix("-") {
            trimmedBase.removeLast()
        }
        if trimmedBase.isEmpty {
            trimmedBase = "s"
        }
        return "\(trimmedBase)\(suffixPart)"
    }

    private static func isLowerAlphaNum(_ scalar: UnicodeScalar) -> Bool {
        (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9")
    }
}

public struct CodeSkillItem: Codable, Sendable, Identifiable, Equatable, Hashable {
    public var id: String { "\(source):\(name)" }
    public let slug: String?
    public let name: String
    public let description: String
    public let source: String
    public let scope: String?
    public let editable: Bool?
    public let shared: Bool?
    public let autoInvoke: Bool?
    public let path: String
    public let updatedAt: String?
    public let body: String?
    public let content: String?

    public var effectiveSlug: String {
        if let slug, !slug.isEmpty { return slug }
        return name
    }

    /// Single whitespace-free token used to invoke this skill via `/<token>` across Local and Cloud targets.
    public var slashToken: String {
        if let slug, !slug.isEmpty, !slug.contains(where: \.isWhitespace) {
            return slug
        }
        if !name.isEmpty, !name.contains(where: \.isWhitespace) {
            return name
        }
        return effectiveSlug
    }

    public var effectiveScope: String {
        if let scope, !scope.isEmpty { return scope }
        return source == "project" ? "project" : "local"
    }

    public var isEditable: Bool {
        editable == true || effectiveScope == "account"
    }

    public var isShared: Bool {
        shared == true
    }

    public var isAutoInvokeEnabled: Bool {
        autoInvoke == true
    }

    public init(
        slug: String? = nil,
        name: String,
        description: String,
        source: String,
        scope: String? = nil,
        editable: Bool? = nil,
        shared: Bool? = nil,
        autoInvoke: Bool? = nil,
        path: String,
        updatedAt: String? = nil,
        body: String? = nil,
        content: String? = nil
    ) {
        self.slug = slug
        self.name = name
        self.description = description
        self.source = source
        self.scope = scope
        self.editable = editable
        self.shared = shared
        self.autoInvoke = autoInvoke
        self.path = path
        self.updatedAt = updatedAt
        self.body = body
        self.content = content
    }
}

public struct CodeSkillDetail: Codable, Sendable, Identifiable, Equatable, Hashable {
    public var id: String { "\(scope):\(slug)" }
    public let slug: String
    public let name: String
    public let description: String
    public let source: String
    public let scope: String
    public let editable: Bool
    public let shared: Bool?
    public let autoInvoke: Bool?
    public let path: String
    public let updatedAt: String?
    public let body: String
    public let content: String?

    public var isShared: Bool {
        shared == true
    }

    public var isAutoInvokeEnabled: Bool {
        autoInvoke == true
    }

    public init(
        slug: String,
        name: String,
        description: String,
        source: String,
        scope: String,
        editable: Bool,
        shared: Bool? = nil,
        autoInvoke: Bool? = nil,
        path: String,
        updatedAt: String? = nil,
        body: String,
        content: String? = nil
    ) {
        self.slug = slug
        self.name = name
        self.description = description
        self.source = source
        self.scope = scope
        self.editable = editable
        self.shared = shared
        self.autoInvoke = autoInvoke
        self.path = path
        self.updatedAt = updatedAt
        self.body = body
        self.content = content
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedName = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        let decodedSlug = try c.decodeIfPresent(String.self, forKey: .slug)
        self.slug = (decodedSlug?.isEmpty == false) ? decodedSlug! : decodedName
        self.name = decodedName.isEmpty ? self.slug : decodedName
        self.description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        self.source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        self.scope = try c.decodeIfPresent(String.self, forKey: .scope) ?? "account"
        self.editable = try c.decodeIfPresent(Bool.self, forKey: .editable) ?? false
        self.shared = try c.decodeIfPresent(Bool.self, forKey: .shared)
        self.autoInvoke = try c.decodeIfPresent(Bool.self, forKey: .autoInvoke)
        self.path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        self.updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
        let decodedContent = try c.decodeIfPresent(String.self, forKey: .content)
        self.body = try c.decodeIfPresent(String.self, forKey: .body) ?? decodedContent ?? ""
        self.content = decodedContent
    }

    public var asItem: CodeSkillItem {
        CodeSkillItem(
            slug: slug,
            name: name,
            description: description,
            source: source,
            scope: scope,
            editable: editable,
            shared: shared,
            autoInvoke: autoInvoke,
            path: path,
            updatedAt: updatedAt,
            body: body,
            content: content
        )
    }
}

public struct CodeSkillSyncEntry: Codable, Sendable, Equatable, Hashable {
    public let slug: String
    public let description: String
    public let body: String
    public let content: String?
    public let shared: Bool?
    public let autoInvoke: Bool?

    public init(
        slug: String,
        description: String,
        body: String,
        content: String? = nil,
        shared: Bool? = nil,
        autoInvoke: Bool? = nil
    ) {
        self.slug = slug
        self.description = description
        self.body = body
        self.content = content
        self.shared = shared
        self.autoInvoke = autoInvoke
    }
}

public enum CodeSkillSelection: Hashable, Sendable {
    case account(slug: String)
    case newSkill
}

public struct CodeSkillEditorDraft: Equatable, Sendable {
    public let isNew: Bool
    public let originalSlug: String
    public let originalDescription: String
    public let originalBody: String
    public let originalShared: Bool
    public let originalAutoInvoke: Bool

    public var slug: String
    public var description: String
    public var body: String
    public var shared: Bool
    public var autoInvoke: Bool

    public init(
        isNew: Bool,
        slug: String,
        description: String,
        body: String,
        shared: Bool = false,
        autoInvoke: Bool = false
    ) {
        self.isNew = isNew
        self.originalSlug = slug
        self.originalDescription = description
        self.originalBody = body
        self.originalShared = shared
        self.originalAutoInvoke = autoInvoke
        self.slug = slug
        self.description = description
        self.body = body
        self.shared = shared
        self.autoInvoke = autoInvoke
    }

    public static func new() -> CodeSkillEditorDraft {
        CodeSkillEditorDraft(isNew: true, slug: "", description: "", body: "", shared: false, autoInvoke: false)
    }

    public static func editing(
        slug: String,
        description: String,
        body: String,
        shared: Bool,
        autoInvoke: Bool
    ) -> CodeSkillEditorDraft {
        CodeSkillEditorDraft(
            isNew: false,
            slug: slug,
            description: description,
            body: body,
            shared: shared,
            autoInvoke: autoInvoke
        )
    }

    public var trimmedSlug: String {
        slug.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isSlugValid: Bool {
        CodeSkillValidation.isValidSlug(trimmedSlug)
    }

    public var canSave: Bool {
        isSlugValid && !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func willOverwriteExisting(in existingSlugs: Set<String>) -> Bool {
        isNew && isSlugValid && existingSlugs.contains(trimmedSlug)
    }

    public var hasUnsavedChanges: Bool {
        if isNew {
            return !trimmedSlug.isEmpty
                || !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || shared
                || autoInvoke
        }
        return description != originalDescription
            || body != originalBody
            || shared != originalShared
            || autoInvoke != originalAutoInvoke
    }
}

public enum CodeSkillBrowser {
    public static func filterAccountSkills(_ skills: [CodeSkillItem], query: String) -> [CodeSkillItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return skills }
        return skills.filter { skill in
            skill.effectiveSlug.lowercased().contains(trimmed)
                || skill.name.lowercased().contains(trimmed)
                || skill.description.lowercased().contains(trimmed)
                || (skill.body?.lowercased().contains(trimmed) ?? false)
        }
    }

    public static func reconcileSelection(
        _ current: CodeSkillSelection?,
        accountSkills: [CodeSkillItem]
    ) -> CodeSkillSelection? {
        switch current {
        case .newSkill:
            return .newSkill
        case .account(let slug):
            if accountSkills.contains(where: { $0.effectiveSlug == slug }) {
                return current
            }
        case nil:
            break
        }
        if let first = accountSkills.first {
            return .account(slug: first.effectiveSlug)
        }
        return nil
    }

    public static func stepSelection(
        from current: CodeSkillSelection?,
        delta: Int,
        accountSkills: [CodeSkillItem]
    ) -> CodeSkillSelection? {
        let ordered: [CodeSkillSelection] = accountSkills.map { .account(slug: $0.effectiveSlug) }
        guard !ordered.isEmpty else { return nil }
        guard let current, let idx = ordered.firstIndex(of: current) else {
            return delta >= 0 ? ordered.first : ordered.last
        }
        let nextIdx = max(0, min(ordered.count - 1, idx + delta))
        return ordered[nextIdx]
    }

    public static func nextSelectionAfterDelete(
        remainingAccountSkills: [CodeSkillItem],
        previousIndex: Int?
    ) -> CodeSkillSelection? {
        if !remainingAccountSkills.isEmpty {
            let targetIndex = max(0, min(previousIndex ?? 0, remainingAccountSkills.count - 1))
            return .account(slug: remainingAccountSkills[targetIndex].effectiveSlug)
        }
        return nil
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

/// Member-scoped Worker plugin gateway token pushed to the Mac's local `morphcode bridge` so local
/// agy, Claude, and Codex turns share the exact same common plugins as cloud turns.
public struct CodePluginGatewayToken: Codable, Sendable, Equatable {
    public let pluginsUrl: String
    public let token: String
    public let expiresAt: String
    public let connectedProviders: [String]
    public let revision: String?

    public init(
        pluginsUrl: String,
        token: String,
        expiresAt: String,
        connectedProviders: [String] = [],
        revision: String? = nil
    ) {
        self.pluginsUrl = pluginsUrl
        self.token = token
        self.expiresAt = expiresAt
        self.connectedProviders = connectedProviders
        self.revision = revision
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
    /// Whether threads are retitled on their own mid-conversation; nil, never saved, means on.
    public var titleAutoRefresh: Bool?

    /// Compatibility accessors retained until project AGENTS.md editing moves to workspace files.
    public var projectAgentsMd: String? { nil }
    public var projectAgentsPath: String? { nil }

    public init(
        agentsMd: String = "",
        agentsMdPath: String? = nil,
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
        workerHarnesses: [String: String]? = nil,
        titleAutoRefresh: Bool? = nil
    ) {
        self.agentsMd = agentsMd
        self.agentsMdPath = agentsMdPath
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
        self.titleAutoRefresh = titleAutoRefresh
    }

    public func harnessMode(for provider: String) -> CodeProviderHarnessMode {
        let key = provider.lowercased()
        if key == "agy" {
            return .native
        }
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
    public let activeTurns: Int?
    public let executableIdentity: String?
    public let executableStale: Bool?

    public init(
        status: String? = nil,
        version: String? = nil,
        minAppVersion: String? = nil,
        protocolVersion: Int? = nil,
        capabilities: [String]? = nil,
        activeTurns: Int? = nil,
        executableIdentity: String? = nil,
        executableStale: Bool? = nil
    ) {
        self.status = status
        self.version = version
        self.minAppVersion = minAppVersion
        self.protocolVersion = protocolVersion
        self.capabilities = capabilities
        self.activeTurns = activeTurns
        self.executableIdentity = executableIdentity
        self.executableStale = executableStale
    }

    /// Whether this daemon takes the threads, pull requests, projects and models a request references.
    public var takesReferences: Bool {
        capabilities?.contains(CodeContextReference.daemonCapability) == true
    }

    /// Whether this daemon runs checkpointed workflows and general webhooks (`/v1/code/workflows`).
    public var takesWorkflows: Bool {
        capabilities?.contains("workflows") == true
    }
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

/// One Mac connected to the server's relay for multi-Mac targeting.
public struct MacFolder: Codable, Sendable, Identifiable, Hashable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let isGitRepo: Bool

    public init(name: String, path: String, isGitRepo: Bool) {
        self.name = name
        self.path = path
        self.isGitRepo = isGitRepo
    }
}

/// The folders inside one folder of the member's Mac. The Mac lists folders under its home folder only.
public struct MacFolderListing: Codable, Sendable, Equatable {
    public let path: String
    /// The folder above, or empty at the home folder.
    public let parent: String
    public let home: String
    public let folders: [MacFolder]

    public init(path: String, parent: String, home: String, folders: [MacFolder]) {
        self.path = path
        self.parent = parent
        self.home = home
        self.folders = folders
    }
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
    public let approvals: [CodeApproval]?
    public let hasMore: Bool?
    public let totalCount: Int?
    public let cursorInvalidated: Bool?
    public let isDelta: Bool?

    public init(
        thread: CodeThread,
        messages: [CodeMessage],
        artifacts: [CodeArtifact],
        approvals: [CodeApproval]? = nil,
        hasMore: Bool? = nil,
        totalCount: Int? = nil,
        cursorInvalidated: Bool? = nil,
        isDelta: Bool? = nil
    ) {
        self.thread = thread
        self.messages = messages
        self.artifacts = artifacts
        self.approvals = approvals
        self.hasMore = hasMore
        self.totalCount = totalCount
        self.cursorInvalidated = cursorInvalidated
        self.isDelta = isDelta
    }
}

/// Response for conditional/delta Code message fetches (`?after=<messageId>` or standard paged fetch).
/// When `isDelta` is `true`, `thread` and `artifacts` may be omitted by the server and only messages
/// strictly newer than `after` are included.
public struct CodeMessagesDeltaResponse: Codable, Sendable, Equatable {
    public let thread: CodeThread?
    public let messages: [CodeMessage]
    public let artifacts: [CodeArtifact]
    public let approvals: [CodeApproval]?
    public let hasMore: Bool?
    public let totalCount: Int?
    public let cursorInvalidated: Bool?
    public let isDelta: Bool

    public init(
        thread: CodeThread? = nil,
        messages: [CodeMessage],
        artifacts: [CodeArtifact] = [],
        approvals: [CodeApproval]? = nil,
        hasMore: Bool? = nil,
        totalCount: Int? = nil,
        cursorInvalidated: Bool? = nil,
        isDelta: Bool = false
    ) {
        self.thread = thread
        self.messages = messages
        self.artifacts = artifacts
        self.approvals = approvals
        self.hasMore = hasMore
        self.totalCount = totalCount
        self.cursorInvalidated = cursorInvalidated
        self.isDelta = isDelta
    }

    private enum CodingKeys: String, CodingKey {
        case thread, messages, artifacts, approvals, hasMore, totalCount, cursorInvalidated, isDelta
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.thread = try c.decodeIfPresent(CodeThread.self, forKey: .thread)
        self.messages = try c.decodeIfPresent([CodeMessage].self, forKey: .messages) ?? []
        self.artifacts = try c.decodeIfPresent([CodeArtifact].self, forKey: .artifacts) ?? []
        self.approvals = try c.decodeIfPresent([CodeApproval].self, forKey: .approvals)
        self.hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore)
        self.totalCount = try c.decodeIfPresent(Int.self, forKey: .totalCount)
        self.cursorInvalidated = try c.decodeIfPresent(Bool.self, forKey: .cursorInvalidated)
        self.isDelta = try c.decodeIfPresent(Bool.self, forKey: .isDelta) ?? false
    }
}

public struct CodeSendMessageResponse: Codable, Sendable, Equatable {
    public let thread: CodeThread
    /// The stored request. A `/goal` control answer (`goalControl == true`) stores no message; decoding then fills
    /// an empty placeholder (`id == ""`), so check `isGoalControl` before appending it to the conversation.
    public let userMessage: CodeMessage
    /// The stored reply when the server waited for the turn; a background send answers before the reply
    /// exists, and the reply then arrives on the thread's stream.
    public let reply: CodeMessage?
    public let approval: CodeApproval?
    /// True when the prompt was a `/goal` slash command the daemon handled without running a turn (ENG-7625).
    public var goalControl: Bool? = nil
    /// The `/goal` action the daemon applied (`set`, `status`, `pause`, `resume`, `done`, `clear`).
    public var action: String? = nil
    /// The thread goal after the `/goal` command; nil when cleared or absent.
    public var goal: CodeThreadGoal? = nil
    /// Localized summary of the goal state to show the member.
    public var notice: String? = nil

    public var isGoalControl: Bool { goalControl == true }

    public var goalAction: CodeGoalSlashAction? { action.flatMap(CodeGoalSlashAction.init(rawValue:)) }

    private enum CodingKeys: String, CodingKey {
        case thread, userMessage, reply, approval, goalControl, action, goal, notice
    }
}

extension CodeSendMessageResponse {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let thread = try c.decode(CodeThread.self, forKey: .thread)
        let goalControl = try c.decodeIfPresent(Bool.self, forKey: .goalControl)
        let userMessage: CodeMessage
        if goalControl == true, !c.contains(.userMessage) {
            userMessage = CodeMessage(id: "", threadId: thread.id, role: "user", content: "", createdAt: thread.updatedAt)
        } else {
            userMessage = try c.decode(CodeMessage.self, forKey: .userMessage)
        }
        self.init(
            thread: thread,
            userMessage: userMessage,
            reply: try c.decodeIfPresent(CodeMessage.self, forKey: .reply),
            approval: try c.decodeIfPresent(CodeApproval.self, forKey: .approval),
            goalControl: goalControl,
            action: try c.decodeIfPresent(String.self, forKey: .action),
            goal: try c.decodeIfPresent(CodeThreadGoal.self, forKey: .goal),
            notice: try c.decodeIfPresent(String.self, forKey: .notice)
        )
    }
}

/// What the server did with a request sent while a turn may be running: it went into that turn, waits in the
/// queue, or started a turn of its own when none ran.
public struct CodeFollowUpResponse: Codable, Sendable, Equatable {
    public let steered: Bool?
    public let switched: Bool?
    public let queued: Bool?
    public let thread: CodeThread?
    public let userMessage: CodeMessage?
    public let reply: CodeMessage?
    public let approval: CodeApproval?
}

/// Response from `POST /v1/code/threads/{id}/switch-model`.
public struct CodeSwitchModelResponse: Codable, Sendable, Equatable {
    public let switched: Bool?
    public let running: Bool?
    public let thread: CodeThread?

    public init(switched: Bool? = nil, running: Bool? = nil, thread: CodeThread? = nil) {
        self.switched = switched
        self.running = running
        self.thread = thread
    }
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

public struct MorphAuthSession: Codable, Sendable, Equatable {
    public let memberId: String
    public let email: String
    public let displayName: String
    public let avatarUrl: String?

    public init(memberId: String, email: String, displayName: String, avatarUrl: String? = nil) {
        self.memberId = memberId
        self.email = email
        self.displayName = displayName
        self.avatarUrl = avatarUrl
    }

    /// Extracts the unsigned `memberId` claim from a `morph_sess_v1.<payload>.<sig>` token so the app can restore
    /// the member's identity on cold launch before `/v1/auth/me` returns. The server still verifies the HMAC signature.
    public static func memberId(fromSessionToken token: String?) -> String? {
        guard let raw = token?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.hasPrefix("morph_sess_v1.") else {
            return nil
        }
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var b64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 {
            b64 += String(repeating: "=", count: 4 - rem)
        }
        guard let data = Data(base64Encoded: b64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = json["memberId"] as? String else {
            return nil
        }
        let cleaned = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return cleaned.isEmpty ? nil : cleaned
    }
}

public struct MorphAuthMeResponse: Codable, Sendable, Equatable {
    public let authenticated: Bool
    public let authMode: String
    public let session: MorphAuthSession
}

public struct GoogleLoginStartResponse: Codable, Sendable, Equatable {
    public let authUrl: String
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
    /// The stored user request that started the turn (on user_message, snapshot, done, and error).
    public let userMessage: CodeMessage?
    /// Stored message ID immediately preceding the first message carried by this event (empty for first message).
    public let prevMessageId: String?
    /// Total stored messages in the thread right after the event's message(s) were persisted.
    public let messageCount: Int?
    /// The thread's state on ready, done and error.
    public let thread: CodeThread?
    /// The managed preview session on preview_open.
    public let preview: CodePreviewSession?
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
        userMessage: CodeMessage? = nil,
        prevMessageId: String? = nil,
        messageCount: Int? = nil,
        thread: CodeThread? = nil,
        preview: CodePreviewSession? = nil,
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
        self.userMessage = userMessage
        self.prevMessageId = prevMessageId
        self.messageCount = messageCount
        self.thread = thread
        self.preview = preview
        self.timestamp = timestamp
    }
}

extension CodeStreamEvent {
    /// What a thread's stream ends with when the server no longer has the thread. The transport makes it from the
    /// server's 404 thread_not_found. No server sends it.
    static func gone(threadId: String) -> CodeStreamEvent {
        CodeStreamEvent(type: "gone", threadId: threadId)
    }
}

/// The suggested next request as the composer shows it.
public enum CodeNextPrompt {
    /// The suggestion to show greyed out, or nil: it shows only in an empty composer with nothing attached, while no
    /// turn runs and no dictation records.
    public static func shown(
        _ nextPrompt: String?,
        composerText: String,
        hasAttachments: Bool,
        isBusy: Bool,
        isDictating: Bool
    ) -> String? {
        guard !isBusy, !isDictating, !hasAttachments,
              !composerText.hasNonWhitespaceContent,
              let prompt = nextPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty
        else { return nil }
        return prompt
    }
}

/// The composer's Resume button, which picks a stopped or failed turn back up by sending `continue`.
public enum CodeTurnResume {
    /// What Resume sends as the next request.
    public static let prompt = "continue"

    /// Whether the empty composer offers Resume: the thread's last message is a stopped or failed reply, nothing
    /// runs, nothing records and nothing waits in the composer.
    public static func isOffered(
        messages: [CodeMessage],
        composerText: String,
        hasAttachments: Bool,
        isBusy: Bool,
        isDictating: Bool
    ) -> Bool {
        guard !isBusy, !isDictating, !hasAttachments,
              !composerText.hasNonWhitespaceContent,
              let last = messages.last
        else { return false }
        return last.isInterruptedTurn
    }
}
