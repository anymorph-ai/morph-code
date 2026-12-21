import Foundation

// ENG-7636: sibling repositories attached to a Morph Code project, and a thread's worktrees in them.
// Shapes match `morphcode/internal/server/multirepo.go` and `morphcode/internal/model/multirepo.go`.

/// The `repo` query value for a git request, or nil when the request targets the primary workspace
/// (`repoId` nil, blank or `primary`).
func codeRepoQueryValue(_ repoId: String?) -> String? {
    guard let trimmed = repoId?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmed.isEmpty, trimmed != "primary" else { return nil }
    return trimmed
}

/// A sibling repository attached to a project next to its primary workspace.
public struct CodeProjectRepo: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let path: String
    public let defaultBranch: String?
    public let addedAt: String?

    public init(id: String, name: String, path: String, defaultBranch: String? = nil, addedAt: String? = nil) {
        self.id = id
        self.name = name
        self.path = path
        self.defaultBranch = defaultBranch
        self.addedAt = addedAt
    }
}

/// A thread's worktree in one of its project's sibling repositories, on the thread's branch.
public struct CodeThreadWorktree: Codable, Equatable, Identifiable, Sendable {
    public var id: String { repoId }
    public let repoId: String
    public let name: String
    public let repoPath: String
    public let worktreePath: String
    public let branch: String
    public let baseBranch: String?

    public init(repoId: String, name: String, repoPath: String, worktreePath: String, branch: String, baseBranch: String? = nil) {
        self.repoId = repoId
        self.name = name
        self.repoPath = repoPath
        self.worktreePath = worktreePath
        self.branch = branch
        self.baseBranch = baseBranch
    }
}

/// The primary workspace as `GET /v1/code/projects/{id}/repos` reports it (`id` is always `primary`).
public struct CodeProjectPrimaryRepo: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let path: String

    public init(id: String = "primary", name: String, path: String) {
        self.id = id
        self.name = name
        self.path = path
    }
}

/// `GET /v1/code/projects/{id}/repos`.
public struct CodeProjectReposResponse: Codable, Equatable, Sendable {
    public let primary: CodeProjectPrimaryRepo
    public let additionalRepos: [CodeProjectRepo]

    public init(primary: CodeProjectPrimaryRepo, additionalRepos: [CodeProjectRepo]) {
        self.primary = primary
        self.additionalRepos = additionalRepos
    }
}

/// `POST /v1/code/projects/{id}/repos` (201).
public struct CodeAddProjectRepoResponse: Codable, Equatable, Sendable {
    public let project: CodeProject
    public let repo: CodeProjectRepo

    public init(project: CodeProject, repo: CodeProjectRepo) {
        self.project = project
        self.repo = repo
    }
}

/// `DELETE /v1/code/projects/{id}/repos/{repoId}`. The folder on disk is never touched.
public struct CodeRemoveProjectRepoResponse: Codable, Equatable, Sendable {
    public let project: CodeProject
    public let deleted: Bool
    public let repoId: String

    public init(project: CodeProject, deleted: Bool, repoId: String) {
        self.project = project
        self.deleted = deleted
        self.repoId = repoId
    }
}

/// `POST /v1/code/threads/{id}/worktrees/sync`.
public struct CodeSyncWorktreesResponse: Codable, Equatable, Sendable {
    public let thread: CodeThread
    public let additionalWorktrees: [CodeThreadWorktree]

    public init(thread: CodeThread, additionalWorktrees: [CodeThreadWorktree]) {
        self.thread = thread
        self.additionalWorktrees = additionalWorktrees
    }
}
