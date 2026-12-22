import Foundation

/// A project's effective configuration: the project settings merged with the repository's `morph.json`.
public struct CodeProjectConfig: Codable, Sendable, Equatable {
    /// `local` or `worktree`.
    public let defaultThreadEnvMode: String?
    public let iconPath: String?
    public let worktreeSubmodules: String?
    public let worktreeSparsePatternsPath: String?
    public let autoCleanupWorktreeOnSettle: Bool
    /// Whether the repository has a `morph.json`.
    public let hasRepoConfig: Bool
    /// Why `morph.json` could not be read, when it exists but is invalid.
    public let configError: String?
    public let scripts: [CodeProjectScript]

    public init(
        defaultThreadEnvMode: String? = nil,
        iconPath: String? = nil,
        worktreeSubmodules: String? = nil,
        worktreeSparsePatternsPath: String? = nil,
        autoCleanupWorktreeOnSettle: Bool = false,
        hasRepoConfig: Bool = false,
        configError: String? = nil,
        scripts: [CodeProjectScript] = []
    ) {
        self.defaultThreadEnvMode = defaultThreadEnvMode
        self.iconPath = iconPath
        self.worktreeSubmodules = worktreeSubmodules
        self.worktreeSparsePatternsPath = worktreeSparsePatternsPath
        self.autoCleanupWorktreeOnSettle = autoCleanupWorktreeOnSettle
        self.hasRepoConfig = hasRepoConfig
        self.configError = configError
        self.scripts = scripts
    }

    private enum CodingKeys: String, CodingKey {
        case defaultThreadEnvMode
        case iconPath
        case worktreeSubmodules
        case worktreeSparsePatternsPath
        case autoCleanupWorktreeOnSettle
        case hasRepoConfig
        case configError
        case scripts
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        defaultThreadEnvMode = try container.decodeIfPresent(String.self, forKey: .defaultThreadEnvMode)
        iconPath = try container.decodeIfPresent(String.self, forKey: .iconPath)
        worktreeSubmodules = try container.decodeIfPresent(String.self, forKey: .worktreeSubmodules)
        worktreeSparsePatternsPath = try container.decodeIfPresent(String.self, forKey: .worktreeSparsePatternsPath)
        autoCleanupWorktreeOnSettle = try container.decodeIfPresent(Bool.self, forKey: .autoCleanupWorktreeOnSettle) ?? false
        hasRepoConfig = try container.decodeIfPresent(Bool.self, forKey: .hasRepoConfig) ?? false
        configError = try container.decodeIfPresent(String.self, forKey: .configError)
        scripts = try container.decodeIfPresent([CodeProjectScript].self, forKey: .scripts) ?? []
    }
}

/// The project settings a member can change. `nil` fields are left as they are.
public struct CodeProjectConfigPatch: Encodable, Sendable, Equatable {
    public var autoCleanupWorktreeOnSettle: Bool?
    public var defaultThreadEnvMode: String?

    public init(autoCleanupWorktreeOnSettle: Bool? = nil, defaultThreadEnvMode: String? = nil) {
        self.autoCleanupWorktreeOnSettle = autoCleanupWorktreeOnSettle
        self.defaultThreadEnvMode = defaultThreadEnvMode
    }
}

/// The reply to a project config change: the saved project and the new effective config.
public struct CodeProjectConfigUpdateResponse: Decodable, Sendable, Equatable {
    public let project: CodeProject?
    public let config: CodeProjectConfig

    public init(project: CodeProject? = nil, config: CodeProjectConfig) {
        self.project = project
        self.config = config
    }
}

/// One thread worktree the cleanup removed or kept.
public struct CodeWorktreeCleanupEntry: Codable, Sendable, Identifiable, Equatable {
    public let threadId: String
    public let worktreePath: String
    public let branch: String?
    /// `cleaned` or `skipped`.
    public let status: String
    /// Why a worktree was kept, such as uncommitted changes.
    public let reason: String?

    public var id: String { "\(threadId):\(worktreePath)" }

    public init(threadId: String, worktreePath: String, branch: String? = nil, status: String, reason: String? = nil) {
        self.threadId = threadId
        self.worktreePath = worktreePath
        self.branch = branch
        self.status = status
        self.reason = reason
    }
}

/// The result of removing settled threads' worktrees in a project.
public struct CodeWorktreeCleanupResult: Codable, Sendable, Equatable {
    public let cleaned: [CodeWorktreeCleanupEntry]
    public let skipped: [CodeWorktreeCleanupEntry]
    /// The project's git status after the cleanup, when the server sends it.
    public let git: CodeGitStatus?

    public init(cleaned: [CodeWorktreeCleanupEntry] = [], skipped: [CodeWorktreeCleanupEntry] = [], git: CodeGitStatus? = nil) {
        self.cleaned = cleaned
        self.skipped = skipped
        self.git = git
    }

    private enum CodingKeys: String, CodingKey {
        case cleaned
        case skipped
        case git
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        cleaned = try container.decodeIfPresent([CodeWorktreeCleanupEntry].self, forKey: .cleaned) ?? []
        skipped = try container.decodeIfPresent([CodeWorktreeCleanupEntry].self, forKey: .skipped) ?? []
        git = try container.decodeIfPresent(CodeGitStatus.self, forKey: .git)
    }
}
