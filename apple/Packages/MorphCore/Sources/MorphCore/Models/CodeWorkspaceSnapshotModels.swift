import Foundation

// Named workspace snapshots (`/v1/code/threads/{id}/snapshots`, ENG-7638): a thread's working folder saved
// under a title, compared with the live folder and restored onto it.

public struct CodeWorkspaceSnapshot: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var projectId: String
    public var threadId: String
    public var memberId: String?
    public var title: String
    public var note: String?
    public var branch: String?
    public var headSha: String?
    public var treeSha: String?
    public var fileCount: Int
    public var insertions: Int
    public var deletions: Int
    /// Saved automatically just before a restore, so the restore can be undone.
    public var autoBeforeRestore: Bool
    /// Untracked files and folders left out for their size.
    public var skipped: [String]?
    public var createdAt: String

    public init(
        id: String,
        projectId: String,
        threadId: String,
        memberId: String? = nil,
        title: String,
        note: String? = nil,
        branch: String? = nil,
        headSha: String? = nil,
        treeSha: String? = nil,
        fileCount: Int = 0,
        insertions: Int = 0,
        deletions: Int = 0,
        autoBeforeRestore: Bool = false,
        skipped: [String]? = nil,
        createdAt: String
    ) {
        self.id = id
        self.projectId = projectId
        self.threadId = threadId
        self.memberId = memberId
        self.title = title
        self.note = note
        self.branch = branch
        self.headSha = headSha
        self.treeSha = treeSha
        self.fileCount = fileCount
        self.insertions = insertions
        self.deletions = deletions
        self.autoBeforeRestore = autoBeforeRestore
        self.skipped = skipped
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, projectId, threadId, memberId, title, note, branch, headSha, treeSha
        case fileCount, insertions, deletions, autoBeforeRestore, skipped, createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        projectId = try c.decodeIfPresent(String.self, forKey: .projectId) ?? ""
        threadId = try c.decodeIfPresent(String.self, forKey: .threadId) ?? ""
        memberId = try c.decodeIfPresent(String.self, forKey: .memberId)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        note = try c.decodeIfPresent(String.self, forKey: .note)
        branch = try c.decodeIfPresent(String.self, forKey: .branch)
        headSha = try c.decodeIfPresent(String.self, forKey: .headSha)
        treeSha = try c.decodeIfPresent(String.self, forKey: .treeSha)
        fileCount = try c.decodeIfPresent(Int.self, forKey: .fileCount) ?? 0
        insertions = try c.decodeIfPresent(Int.self, forKey: .insertions) ?? 0
        deletions = try c.decodeIfPresent(Int.self, forKey: .deletions) ?? 0
        autoBeforeRestore = try c.decodeIfPresent(Bool.self, forKey: .autoBeforeRestore) ?? false
        skipped = try c.decodeIfPresent([String].self, forKey: .skipped)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
    }
}

/// A snapshot (old side) compared with the live workspace (new side).
public struct CodeWorkspaceSnapshotDiff: Codable, Sendable, Equatable {
    public var snapshotId: String
    public var files: [CodeGitFileChange]
    public var patch: String
    /// The patch was cut at the server's size cap.
    public var truncated: Bool
    public var insertions: Int
    public var deletions: Int

    public init(
        snapshotId: String,
        files: [CodeGitFileChange] = [],
        patch: String = "",
        truncated: Bool = false,
        insertions: Int = 0,
        deletions: Int = 0
    ) {
        self.snapshotId = snapshotId
        self.files = files
        self.patch = patch
        self.truncated = truncated
        self.insertions = insertions
        self.deletions = deletions
    }

    private enum CodingKeys: String, CodingKey {
        case snapshotId, files, patch, truncated, insertions, deletions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        snapshotId = try c.decodeIfPresent(String.self, forKey: .snapshotId) ?? ""
        files = try c.decodeIfPresent([CodeGitFileChange].self, forKey: .files) ?? []
        patch = try c.decodeIfPresent(String.self, forKey: .patch) ?? ""
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        insertions = try c.decodeIfPresent(Int.self, forKey: .insertions) ?? 0
        deletions = try c.decodeIfPresent(Int.self, forKey: .deletions) ?? 0
    }
}

public struct CodeWorkspaceSnapshotRestoreResult: Codable, Hashable, Sendable {
    public var snapshot: CodeWorkspaceSnapshot
    /// The live folder saved just before the restore; nil when nothing had changed.
    public var backupSnapshot: CodeWorkspaceSnapshot?
    public var restored: [String]
    /// Files changed again while restoring, left as they are.
    public var conflicts: [String]?
    public var skipped: [String]?
    /// The live folder already matched the snapshot, so nothing was written.
    public var unchanged: Bool

    public init(
        snapshot: CodeWorkspaceSnapshot,
        backupSnapshot: CodeWorkspaceSnapshot? = nil,
        restored: [String] = [],
        conflicts: [String]? = nil,
        skipped: [String]? = nil,
        unchanged: Bool = false
    ) {
        self.snapshot = snapshot
        self.backupSnapshot = backupSnapshot
        self.restored = restored
        self.conflicts = conflicts
        self.skipped = skipped
        self.unchanged = unchanged
    }

    private enum CodingKeys: String, CodingKey {
        case snapshot, backupSnapshot, restored, conflicts, skipped, unchanged
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        snapshot = try c.decode(CodeWorkspaceSnapshot.self, forKey: .snapshot)
        backupSnapshot = try c.decodeIfPresent(CodeWorkspaceSnapshot.self, forKey: .backupSnapshot)
        restored = try c.decodeIfPresent([String].self, forKey: .restored) ?? []
        conflicts = try c.decodeIfPresent([String].self, forKey: .conflicts)
        skipped = try c.decodeIfPresent([String].self, forKey: .skipped)
        unchanged = try c.decodeIfPresent(Bool.self, forKey: .unchanged) ?? false
    }
}

public struct CodeWorkspaceSnapshotListResponse: Codable, Hashable, Sendable {
    public var snapshots: [CodeWorkspaceSnapshot]

    public init(snapshots: [CodeWorkspaceSnapshot] = []) {
        self.snapshots = snapshots
    }

    private enum CodingKeys: String, CodingKey {
        case snapshots
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        snapshots = try c.decodeIfPresent([CodeWorkspaceSnapshot].self, forKey: .snapshots) ?? []
    }
}

public struct CodeWorkspaceSnapshotResponse: Codable, Hashable, Sendable {
    public var snapshot: CodeWorkspaceSnapshot

    public init(snapshot: CodeWorkspaceSnapshot) {
        self.snapshot = snapshot
    }
}

public struct CodeWorkspaceSnapshotDiffResponse: Codable, Sendable, Equatable {
    public var diff: CodeWorkspaceSnapshotDiff

    public init(diff: CodeWorkspaceSnapshotDiff) {
        self.diff = diff
    }
}

struct CodeWorkspaceSnapshotCreateRequest: Encodable {
    var title: String
    var note: String?
}
