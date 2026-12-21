import CryptoKit
import Foundation
#if canImport(os)
import os
#endif
import SQLite3
import Synchronization

public enum LocalStoreError: Error, LocalizedError, Sendable {
    case openFailed(String)
    case sqlFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "SQLite open failed: \(msg)"
        case .sqlFailed(let msg): return "SQLite query failed: \(msg)"
        }
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A Morph Code thread or message found by `LocalStore.searchCode(query:limit:)`.
public struct CodeSearchHit: Sendable, Equatable, Identifiable {
    /// The thread's id for a thread, the message's id for a message.
    public let id: String
    public let threadId: String
    public let projectId: String
    /// "thread" or "message".
    public let kind: String
    /// The thread's title.
    public let title: String
    /// The text around the match, or the start of the text.
    public let snippet: String

    public init(id: String, threadId: String, projectId: String, kind: String, title: String, snippet: String) {
        self.id = id
        self.threadId = threadId
        self.projectId = projectId
        self.kind = kind
        self.title = title
        self.snippet = snippet
    }
}


public final class LocalStore: @unchecked Sendable {
    private let writeLock = NSLock()
    private let readLock = NSLock()
    private let bgReadLock = NSLock()
    private let pendingLock = NSLock()
    private let writeQueue = DispatchQueue(label: "ai.anymorph.morphcode.localstore.writer", qos: .utility)

    private let searchObservers = Mutex<[UUID: AsyncStream<Void>.Continuation]>([:])

    #if canImport(os)
    private static let logger = Logger(subsystem: "ai.anymorph.morphcode", category: "LocalStore")
    #endif

    private static func logError(_ context: String, _ error: Error) {
        #if canImport(os)
        logger.error("\(context, privacy: .public): \(error.localizedDescription, privacy: .public)")
        #endif
    }

    private enum PendingCodeOutboxOp {
        case save(CodePendingOutboxItem)
        case delete(id: String)
    }

    private var db: OpaquePointer?
    private var readDb: OpaquePointer?
    private var bgReadDb: OpaquePointer?
    private let hasDedicatedReadConnection: Bool
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let readDecoder = JSONDecoder()
    private let bgReadDecoder = JSONDecoder()
    private let isoFormatter = ISO8601DateFormatter()

    private static func fingerprint(_ data: Data) -> SHA256.Digest {
        SHA256.hash(data: data)
    }

    private static func fingerprintBase64(_ text: String) -> String {
        Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
    }

    private var codeClearEpoch: UInt64 = 0
    private var pendingCodeState: MorphCodeStateSnapshot?
    private var pendingCodeMessages: [String: [CodeMessage]] = [:]
    private var pendingIndexCodeThreads: [String: CodeThread] = [:]
    private var pendingIndexCodeMessages: [String: (projectId: String, threadTitle: String, messages: [CodeMessage])] = [:]
    private var pendingForgetCodeThreads: Set<String> = []
    private var pendingCodeDrafts: [String: String] = [:]
    private var pendingCodeDraftQuotes: [String: [CodeQuote]] = [:]
    private var pendingCodeThreadGroups: [CodeThreadGroup]?
    private var pendingCodeOutboxOps: [String: PendingCodeOutboxOp] = [:]
    private var drainScheduled = false

    private var lastCodeMetaFingerprints: [String: SHA256.Digest] = [:]
    private var lastCodeProjectsFingerprints: [String: SHA256.Digest] = [:]
    private var lastCodeThreadsFingerprints: [String: SHA256.Digest] = [:]
    private var lastCodeSchedulesFingerprints: [String: SHA256.Digest] = [:]
    private var lastCodeProjectDigestsBySource: [String: [String: Data]] = [:]
    private var lastCodeThreadDigestsBySource: [String: [String: Data]] = [:]
    private var lastCodeScheduleDigestsBySource: [String: [String: Data]] = [:]
    private var lastCodeMessagesFingerprints: [String: SHA256.Digest] = [:]
    private var codeMessagesWritesSincePrune: Int = 0

    public static let maxCachedCodeMessageThreads: Int = 120
    public static let maxCachedCodeMessageBytes: Int = 64 * 1024 * 1024
    private static let codeMessagePruneCadence: Int = 16
    private static let minRetainedCodeMessageThreads: Int = 10

    public struct CodeCacheMaintenanceStats: Equatable, Sendable {
        public let removedLegacyMessageMeta: Int
        public let evictedCodeMessageThreads: Int
        public let removedOrphanedSearchThreads: Int
        public let didVacuum: Bool

        public init(
            removedLegacyMessageMeta: Int,
            evictedCodeMessageThreads: Int,
            removedOrphanedSearchThreads: Int,
            didVacuum: Bool
        ) {
            self.removedLegacyMessageMeta = removedLegacyMessageMeta
            self.evictedCodeMessageThreads = evictedCodeMessageThreads
            self.removedOrphanedSearchThreads = removedOrphanedSearchThreads
            self.didVacuum = didVacuum
        }
    }


    public init(path: String = ":memory:") throws {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(
            path,
            &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard rc == SQLITE_OK, let opened = handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(handle)
            throw LocalStoreError.openFailed(msg)
        }
        self.db = opened

        let isInMemory = path.isEmpty || path == ":memory:" || path.hasPrefix("file::memory:")
        if !isInMemory {
            self.hasDedicatedReadConnection = true
        } else {
            self.hasDedicatedReadConnection = false
        }

        try migrate()

        if !isInMemory {
            let openRO: () -> OpaquePointer? = {
                var handle: OpaquePointer?
                let rc = sqlite3_open_v2(
                    path,
                    &handle,
                    SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
                    nil
                )
                if rc == SQLITE_OK, let ro = handle {
                    do {
                        try self.exec("""
                        PRAGMA busy_timeout = 5000;
                        PRAGMA temp_store = MEMORY;
                        PRAGMA cache_size = -4000;
                        PRAGMA mmap_size = 33554432;
                        PRAGMA query_only = ON;
                        """, on: ro)
                        return ro
                    } catch {
                        sqlite3_close(ro)
                        return nil
                    }
                } else {
                    sqlite3_close(handle)
                    return nil
                }
            }
            self.readDb = openRO()
            self.bgReadDb = openRO()
        }
    }

    deinit {
        if let bgReadDb {
            sqlite3_close(bgReadDb)
        }
        if let readDb {
            sqlite3_close(readDb)
        }
        if let db {
            sqlite3_close(db)
        }
    }

    /// Executes a read-only closure on a dedicated WAL reader connection (without contending on `writeLock`).
    /// Set `background: true` for prehydration and FTS search so interactive room reads never queue behind them.
    private func withReadDB<T>(background: Bool = false, _ body: (OpaquePointer?, JSONDecoder) throws -> T) rethrows -> T {
        if background, hasDedicatedReadConnection, let bg = bgReadDb {
            bgReadLock.lock()
            defer { bgReadLock.unlock() }
            return try body(bg, bgReadDecoder)
        }
        if hasDedicatedReadConnection, let ro = readDb {
            readLock.lock()
            defer { readLock.unlock() }
            return try body(ro, readDecoder)
        } else {
            writeLock.lock()
            defer { writeLock.unlock() }
            return try body(db, decoder)
        }
    }


    private func migrate() throws {
        try exec("PRAGMA busy_timeout = 5000;")
        try exec("PRAGMA journal_mode = WAL;")
        try exec("PRAGMA synchronous = NORMAL;")
        try exec("PRAGMA temp_store = MEMORY;")
        try exec("PRAGMA cache_size = -16000;")
        try exec("PRAGMA mmap_size = 67108864;")
        try exec("""
        CREATE TABLE IF NOT EXISTS sync_meta (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );

        CREATE VIRTUAL TABLE IF NOT EXISTS code_search_index USING fts5(
            entity_id UNINDEXED,
            thread_id UNINDEXED,
            project_id UNINDEXED,
            kind UNINDEXED,
            title,
            body,
            tokenize = 'unicode61'
        );

        -- B-tree rowid and content-hash lookup tables so FTS5 point deletes/updates never full-scan UNINDEXED columns.
        CREATE TABLE IF NOT EXISTS code_search_index_map (
            kind TEXT NOT NULL,
            entity_id TEXT NOT NULL,
            thread_id TEXT NOT NULL,
            project_id TEXT NOT NULL,
            title TEXT NOT NULL,
            body_hash TEXT NOT NULL,
            fts_rowid INTEGER NOT NULL,
            PRIMARY KEY (kind, entity_id)
        );

        CREATE INDEX IF NOT EXISTS idx_code_search_index_map_thread
            ON code_search_index_map (thread_id, kind);

        CREATE TABLE IF NOT EXISTS code_projects (
            source TEXT NOT NULL,
            id TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            payload TEXT NOT NULL,
            PRIMARY KEY (source, id)
        );

        CREATE INDEX IF NOT EXISTS idx_code_projects_source_updated
            ON code_projects (source, updated_at DESC);

        CREATE TABLE IF NOT EXISTS code_threads (
            source TEXT NOT NULL,
            id TEXT NOT NULL,
            project_id TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            payload TEXT NOT NULL,
            PRIMARY KEY (source, id)
        );

        CREATE INDEX IF NOT EXISTS idx_code_threads_source_updated
            ON code_threads (source, updated_at DESC);

        CREATE INDEX IF NOT EXISTS idx_code_threads_id
            ON code_threads (id);

        CREATE TABLE IF NOT EXISTS code_messages (
            thread_id TEXT PRIMARY KEY,
            updated_at TEXT NOT NULL,
            payload TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_code_messages_updated_at
            ON code_messages (updated_at DESC);

        CREATE TABLE IF NOT EXISTS code_schedules (
            source TEXT NOT NULL,
            id TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            payload TEXT NOT NULL,
            PRIMARY KEY (source, id)
        );

        CREATE INDEX IF NOT EXISTS idx_code_schedules_source_updated
            ON code_schedules (source, updated_at DESC);

        CREATE TABLE IF NOT EXISTS code_drafts (
            draft_key TEXT PRIMARY KEY,
            text TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS code_draft_quotes (
            draft_key TEXT PRIMARY KEY,
            payload TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS code_thread_groups (
            id TEXT PRIMARY KEY,
            payload_json TEXT NOT NULL,
            sort_order INTEGER NOT NULL DEFAULT 0,
            created_at TEXT NOT NULL DEFAULT ''
        );

        CREATE TABLE IF NOT EXISTS code_pending_outbox (
            id TEXT PRIMARY KEY,
            thread_id TEXT NOT NULL,
            payload_json TEXT NOT NULL,
            created_at REAL NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_code_pending_outbox_created
            ON code_pending_outbox (created_at ASC);
        """)
        try migrateFTS5MapsIfNeededLocked()
    }


    private func exec(_ sql: String, on handle: OpaquePointer? = nil) throws {
        let target = handle ?? db
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(target, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(target))
            sqlite3_free(errMsg)
            throw LocalStoreError.sqlFailed(msg)
        }
    }

    /// Emits once on subscription and after commits to the palette's SQLite indexes. Coalesces queued writes.
    public func searchIndexChanges() -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in
            self?.searchObservers.withLock { $0[id] = nil }
        }
        searchObservers.withLock { $0[id] = continuation }
        continuation.yield(())
        return stream
    }

    private func notifySearchIndexChanged() {
        let observers = searchObservers.withLock { Array($0.values) }
        for observer in observers { observer.yield(()) }
    }


    // MARK: - Morph Code local cache (normalized tables + FTS5)

    public struct CodeWorkspaceMeta: Codable, Sendable, Equatable {
        public var memberId: String
        public var memberOsUser: String?
        public var hostRuntime: String?
        public var daemonVersion: String?
        public var approvals: [CodeApproval]
        public var questions: [CodeUserQuestion]?
        public var approvalRules: [CodeApprovalRule]?
        public var artifacts: [CodeArtifact]
        public var plugins: [CodePluginConnection]
        public var accounts: [CodeAccountView]
        public var clockWarmupEnabled: Bool?
        public var availableModels: [CodeModelOption]?
        public var hasSchedules: Bool
        public var capabilities: [String]?
        public var composerDefaults: CodeComposerDefaults?
        public var titleAutoRefresh: Bool?

        public init(
            memberId: String,
            memberOsUser: String? = nil,
            hostRuntime: String? = nil,
            daemonVersion: String? = nil,
            approvals: [CodeApproval],
            questions: [CodeUserQuestion]? = nil,
            approvalRules: [CodeApprovalRule]? = nil,
            artifacts: [CodeArtifact],
            plugins: [CodePluginConnection],
            accounts: [CodeAccountView],
            clockWarmupEnabled: Bool? = nil,
            availableModels: [CodeModelOption]? = nil,
            hasSchedules: Bool,
            capabilities: [String]? = nil,
            composerDefaults: CodeComposerDefaults? = nil,
            titleAutoRefresh: Bool? = nil
        ) {
            self.memberId = memberId
            self.memberOsUser = memberOsUser
            self.hostRuntime = hostRuntime
            self.daemonVersion = daemonVersion
            self.approvals = approvals
            self.questions = questions
            self.approvalRules = approvalRules
            self.artifacts = artifacts
            self.plugins = plugins
            self.accounts = accounts
            self.clockWarmupEnabled = clockWarmupEnabled
            self.availableModels = availableModels
            self.hasSchedules = hasSchedules
            self.capabilities = capabilities
            self.composerDefaults = composerDefaults
            self.titleAutoRefresh = titleAutoRefresh
        }
    }

    public func cacheCodeState(_ snapshot: MorphCodeStateSnapshot) throws {
        try cacheCodeWorkspace(snapshot, source: "local")
    }

    public func cachedCodeState() throws -> MorphCodeStateSnapshot? {
        try cachedCodeWorkspace(source: "local", legacyMetaKey: "morph_code_state_v1")
    }

    public func cacheMacCodeState(_ snapshot: MorphCodeStateSnapshot) throws {
        try cacheCodeWorkspace(snapshot, source: "local")
    }

    public func cachedMacCodeState() throws -> MorphCodeStateSnapshot? {
        try cachedCodeWorkspace(source: "local", legacyMetaKey: "morph_mac_code_state_v1")
    }

    /// Loads cached local Mac Morph Code state off the caller's actor.
    public func cachedMacCodeStateAsync() async throws -> MorphCodeStateSnapshot? {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) { [self] () throws -> MorphCodeStateSnapshot? in
            try Task.checkCancellation()
            return try self.cachedMacCodeState()
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }


    private func loadCodeRowDigestsLocked(table: String, source: String) throws -> [String: Data] {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT id, payload FROM \(table) WHERE source = ?;", -1, &stmt, nil) == SQLITE_OK else {
            throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(stmt, 1, source, -1, sqliteTransient)
        var map: [String: Data] = [:]
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
            }
            if let idPtr = sqlite3_column_text(stmt, 0), let payloadPtr = sqlite3_column_blob(stmt, 1) {
                let count = Int(sqlite3_column_bytes(stmt, 1))
                let data = Data(bytes: payloadPtr, count: count)
                map[String(cString: idPtr)] = Data(SHA256.hash(data: data))
            }
        }
        return map
    }

    private func cacheCodeWorkspace(
        _ snapshot: MorphCodeStateSnapshot,
        source: String,
        orgId: String? = nil,
        serverURL: String? = nil
    ) throws {
        let meta = CodeWorkspaceMeta(
            memberId: snapshot.memberId,
            memberOsUser: snapshot.memberOsUser,
            hostRuntime: snapshot.hostRuntime,
            daemonVersion: snapshot.daemonVersion,
            approvals: snapshot.approvals,
            questions: snapshot.questions,
            approvalRules: snapshot.approvalRules,
            artifacts: snapshot.artifacts,
            plugins: snapshot.plugins,
            accounts: snapshot.accounts,
            clockWarmupEnabled: snapshot.clockWarmupEnabled,
            availableModels: snapshot.availableModels,
            hasSchedules: snapshot.schedules != nil,
            capabilities: snapshot.capabilities,
            composerDefaults: snapshot.composerDefaults,
            titleAutoRefresh: snapshot.titleAutoRefresh
        )
        // Encode and hash every row once outside `writeLock` with deterministic `.sortedKeys`.
        let localEncoder = JSONEncoder()
        localEncoder.outputFormatting = [.sortedKeys]
        let metaData = try localEncoder.encode(meta)
        let metaDigest = Self.fingerprint(metaData)

        var projectsHasher = SHA256()
        var encodedProjects: [(project: CodeProject, payloadData: Data, digest: Data)] = []
        encodedProjects.reserveCapacity(snapshot.projects.count)
        for project in snapshot.projects {
            let data = try localEncoder.encode(project)
            let digest = Data(SHA256.hash(data: data))
            projectsHasher.update(data: digest)
            encodedProjects.append((project, data, digest))
        }
        let projectsDigest = projectsHasher.finalize()

        var threadsHasher = SHA256()
        var encodedThreads: [(thread: CodeThread, payloadData: Data, digest: Data)] = []
        encodedThreads.reserveCapacity(snapshot.threads.count)
        for thread in snapshot.threads {
            let data = try localEncoder.encode(thread)
            let digest = Data(SHA256.hash(data: data))
            threadsHasher.update(data: digest)
            encodedThreads.append((thread, data, digest))
        }
        let threadsDigest = threadsHasher.finalize()

        let schedulesList = snapshot.schedules ?? []
        var schedulesHasher = SHA256()
        var encodedSchedules: [(schedule: CodeSchedule, payloadData: Data, digest: Data)] = []
        encodedSchedules.reserveCapacity(schedulesList.count)
        for schedule in schedulesList {
            let data = try localEncoder.encode(schedule)
            let digest = Data(SHA256.hash(data: data))
            schedulesHasher.update(data: digest)
            encodedSchedules.append((schedule, data, digest))
        }
        let schedulesDigest = schedulesHasher.finalize()

        writeLock.lock()
        defer { writeLock.unlock() }
        let metaChanged = lastCodeMetaFingerprints[source] != metaDigest
        let projectsChanged = lastCodeProjectsFingerprints[source] != projectsDigest
        let threadsChanged = lastCodeThreadsFingerprints[source] != threadsDigest
        let schedulesChanged = lastCodeSchedulesFingerprints[source] != schedulesDigest
        if !metaChanged && !projectsChanged && !threadsChanged && !schedulesChanged {
            return
        }

        let projectsById: [String: CodeProject] = (threadsChanged || projectsChanged)
            ? Dictionary(snapshot.projects.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            : [:]

        // Per-row SHA-256 diff for projects.
        var nextProjectDigests: [String: Data]?
        var changedProjects: [(CodeProject, String)] = []
        var removedProjectIds: [String] = []
        var changedProjectIds = Set<String>()
        if projectsChanged {
            let previousProjects = try lastCodeProjectDigestsBySource[source]
                ?? loadCodeRowDigestsLocked(table: "code_projects", source: source)
            var next: [String: Data] = [:]
            next.reserveCapacity(encodedProjects.count)
            for entry in encodedProjects {
                next[entry.project.id] = entry.digest
                if previousProjects[entry.project.id] != entry.digest {
                    changedProjects.append((entry.project, String(decoding: entry.payloadData, as: UTF8.self)))
                    changedProjectIds.insert(entry.project.id)
                }
            }
            for oldId in previousProjects.keys where next[oldId] == nil {
                removedProjectIds.append(oldId)
                changedProjectIds.insert(oldId)
            }
            nextProjectDigests = next
        }

        // Per-row SHA-256 diff for threads.
        var nextThreadDigests: [String: Data]?
        var changedThreads: [(CodeThread, String)] = []
        var changedThreadIds = Set<String>()
        var removedThreadIds = Set<String>()
        if threadsChanged {
            let previousThreads = try lastCodeThreadDigestsBySource[source]
                ?? loadCodeRowDigestsLocked(table: "code_threads", source: source)
            var next: [String: Data] = [:]
            next.reserveCapacity(encodedThreads.count)
            for entry in encodedThreads {
                next[entry.thread.id] = entry.digest
                if previousThreads[entry.thread.id] != entry.digest {
                    changedThreads.append((entry.thread, String(decoding: entry.payloadData, as: UTF8.self)))
                    changedThreadIds.insert(entry.thread.id)
                }
            }
            for oldId in previousThreads.keys where next[oldId] == nil {
                removedThreadIds.insert(oldId)
            }
            nextThreadDigests = next
        }

        // Per-row SHA-256 diff for schedules.
        var nextScheduleDigests: [String: Data]?
        var changedSchedules: [(CodeSchedule, String)] = []
        var removedScheduleIds: [String] = []
        if schedulesChanged {
            let previousSchedules = try lastCodeScheduleDigestsBySource[source]
                ?? loadCodeRowDigestsLocked(table: "code_schedules", source: source)
            var next: [String: Data] = [:]
            next.reserveCapacity(encodedSchedules.count)
            for entry in encodedSchedules {
                next[entry.schedule.id] = entry.digest
                if previousSchedules[entry.schedule.id] != entry.digest {
                    changedSchedules.append((entry.schedule, String(decoding: entry.payloadData, as: UTF8.self)))
                }
            }
            for oldId in previousSchedules.keys where next[oldId] == nil {
                removedScheduleIds.append(oldId)
            }
            nextScheduleDigests = next
        }

        let hasAnyRowWrite = metaChanged
            || !changedProjects.isEmpty || !removedProjectIds.isEmpty
            || !changedThreads.isEmpty || !removedThreadIds.isEmpty
            || !changedSchedules.isEmpty || !removedScheduleIds.isEmpty
        if !hasAnyRowWrite {
            lastCodeMetaFingerprints[source] = metaDigest
            lastCodeProjectsFingerprints[source] = projectsDigest
            lastCodeThreadsFingerprints[source] = threadsDigest
            lastCodeSchedulesFingerprints[source] = schedulesDigest
            if let nextProjectDigests { lastCodeProjectDigestsBySource[source] = nextProjectDigests }
            if let nextThreadDigests { lastCodeThreadDigestsBySource[source] = nextThreadDigests }
            if let nextScheduleDigests { lastCodeScheduleDigestsBySource[source] = nextScheduleDigests }
            return
        }

        var orphanedThreadIds: [String] = []
        var searchMutated = false

        try exec("BEGIN IMMEDIATE TRANSACTION;")
        do {
            if metaChanged {
                try upsertMetaLocked(key: "morph_code_meta:\(source)", value: String(decoding: metaData, as: UTF8.self))
            }
            if !removedProjectIds.isEmpty {
                for removedId in removedProjectIds {
                    try runStatement("DELETE FROM code_projects WHERE source = ? AND id = ?;", bindings: [source, removedId])
                }
            }
            for (project, json) in changedProjects {
                try runStatement(
                    "INSERT OR REPLACE INTO code_projects (source, id, updated_at, payload) VALUES (?, ?, ?, ?);",
                    bindings: [source, project.id, project.updatedAt, json]
                )
            }
            if !removedThreadIds.isEmpty {
                for removedId in removedThreadIds {
                    try runStatement("DELETE FROM code_threads WHERE source = ? AND id = ?;", bindings: [source, removedId])
                }
            }
            for (thread, json) in changedThreads {
                try runStatement(
                    "INSERT OR REPLACE INTO code_threads (source, id, project_id, updated_at, payload) VALUES (?, ?, ?, ?, ?);",
                    bindings: [source, thread.id, thread.projectId, thread.updatedAt, json]
                )
            }
            if !changedThreadIds.isEmpty || !changedProjectIds.isEmpty {
                for thread in snapshot.threads where changedThreadIds.contains(thread.id) || changedProjectIds.contains(thread.projectId) {
                    if thread.isHiddenChild {
                        if try deleteCodeSearchThreadLocked(threadId: thread.id) {
                            searchMutated = true
                        }
                    } else {
                        let project = projectsById[thread.projectId]
                        let indexedBody = Self.codeThreadSearchBody(thread: thread, project: project, source: source)
                        if try upsertCodeThreadSearchLocked(
                            threadId: thread.id,
                            projectId: thread.projectId,
                            title: thread.title,
                            body: indexedBody
                        ) {
                            searchMutated = true
                        }
                    }
                }
            }
            if !removedThreadIds.isEmpty {
                let purgeResult = try purgeOrphanedCodeThreadsLocked(removedThreadIds)
                orphanedThreadIds = purgeResult.orphaned
                if purgeResult.searchMutated {
                    searchMutated = true
                }
            }
            if !removedScheduleIds.isEmpty {
                for removedId in removedScheduleIds {
                    try runStatement("DELETE FROM code_schedules WHERE source = ? AND id = ?;", bindings: [source, removedId])
                }
            }
            for (schedule, json) in changedSchedules {
                try runStatement(
                    "INSERT OR REPLACE INTO code_schedules (source, id, updated_at, payload) VALUES (?, ?, ?, ?);",
                    bindings: [source, schedule.id, schedule.updatedAt, json]
                )
            }
            try exec("COMMIT;")
            if searchMutated { notifySearchIndexChanged() }
            lastCodeMetaFingerprints[source] = metaDigest
            lastCodeProjectsFingerprints[source] = projectsDigest
            lastCodeThreadsFingerprints[source] = threadsDigest
            lastCodeSchedulesFingerprints[source] = schedulesDigest
            if let nextProjectDigests { lastCodeProjectDigestsBySource[source] = nextProjectDigests }
            if let nextThreadDigests { lastCodeThreadDigestsBySource[source] = nextThreadDigests }
            if let nextScheduleDigests { lastCodeScheduleDigestsBySource[source] = nextScheduleDigests }
            for removedId in orphanedThreadIds {
                lastCodeMessagesFingerprints.removeValue(forKey: removedId)
            }
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    private func fetchThreadIdsLocked(source: String) throws -> Set<String> {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT id FROM code_threads WHERE source = ?;", -1, &stmt, nil) == SQLITE_OK else {
            throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(stmt, 1, source, -1, sqliteTransient)
        var ids = Set<String>()
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
            }
            if let cStr = sqlite3_column_text(stmt, 0) {
                ids.insert(String(cString: cStr))
            }
        }
        return ids
    }

    private func purgeOrphanedCodeThreadsLocked(_ candidateIds: Set<String>) throws -> (orphaned: [String], searchMutated: Bool) {
        guard !candidateIds.isEmpty else { return ([], false) }
        var checkStmt: OpaquePointer?
        defer { sqlite3_finalize(checkStmt) }
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM code_threads WHERE id = ? LIMIT 1;", -1, &checkStmt, nil) == SQLITE_OK else {
            throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        var orphaned: [String] = []
        var searchMutated = false
        for threadId in candidateIds {
            sqlite3_reset(checkStmt)
            sqlite3_clear_bindings(checkStmt)
            sqlite3_bind_text(checkStmt, 1, threadId, -1, sqliteTransient)
            let rc = sqlite3_step(checkStmt)
            if rc == SQLITE_ROW {
                continue
            }
            guard rc == SQLITE_DONE else {
                throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
            }
            if try deleteCodeSearchThreadLocked(threadId: threadId) {
                searchMutated = true
            }
            try runStatement("DELETE FROM code_messages WHERE thread_id = ?;", bindings: [threadId])
            try runStatement("DELETE FROM sync_meta WHERE key = ?;", bindings: ["morph_code_msgs:\(threadId)"])
            orphaned.append(threadId)
        }
        return (orphaned, searchMutated)
    }

    private func cachedCodeWorkspace(
        source: String,
        legacyMetaKey: String?
    ) throws -> MorphCodeStateSnapshot? {
        // Copy raw payload blobs under `readLock` and release the lock before JSON decoding.
        enum RawWorkspace {
            case normalized(metaData: Data, projects: [Data], threads: [Data], schedules: [Data])
            case legacy(Data)
        }
        let rawWorkspace: RawWorkspace? = try withReadDB { handle, _ in
            if let metaJSON = try fetchMeta(key: "morph_code_meta:\(source)", on: handle) {
                let projectBlobs = try fetchRawPayloads(
                    sql: "SELECT payload FROM code_projects WHERE source = ? ORDER BY updated_at DESC;",
                    bind: [source],
                    on: handle
                )
                let threadBlobs = try fetchRawPayloads(
                    sql: "SELECT payload FROM code_threads WHERE source = ? ORDER BY updated_at DESC;",
                    bind: [source],
                    on: handle
                )
                let scheduleBlobs = try fetchRawPayloads(
                    sql: "SELECT payload FROM code_schedules WHERE source = ? ORDER BY updated_at DESC;",
                    bind: [source],
                    on: handle
                )
                return .normalized(
                    metaData: Data(metaJSON.utf8),
                    projects: projectBlobs,
                    threads: threadBlobs,
                    schedules: scheduleBlobs
                )
            }
            guard let legacyMetaKey,
                  let json = try fetchMeta(key: legacyMetaKey, on: handle) else {
                return nil
            }
            return .legacy(Data(json.utf8))
        }
        guard let rawWorkspace else { return nil }
        let dec = JSONDecoder()
        switch rawWorkspace {
        case .normalized(let metaData, let projectBlobs, let threadBlobs, let scheduleBlobs):
            let meta: CodeWorkspaceMeta
            do {
                meta = try dec.decode(CodeWorkspaceMeta.self, from: metaData)
            } catch {
                Self.logError("cachedCodeWorkspace decode meta (\(source))", error)
                return nil
            }
            let projects = Self.decodePayloads(projectBlobs, as: CodeProject.self, context: "cachedCodeWorkspace.projects", using: dec)
            let threads = Self.decodePayloads(threadBlobs, as: CodeThread.self, context: "cachedCodeWorkspace.threads", using: dec)
            let schedules: [CodeSchedule]? = meta.hasSchedules
                ? Self.decodePayloads(scheduleBlobs, as: CodeSchedule.self, context: "cachedCodeWorkspace.schedules", using: dec)
                : nil
            return MorphCodeStateSnapshot(
                memberId: meta.memberId,
                memberOsUser: meta.memberOsUser,
                hostRuntime: meta.hostRuntime,
                daemonVersion: meta.daemonVersion,
                    projects: projects,
                threads: threads,
                approvals: meta.approvals,
                questions: meta.questions,
                approvalRules: meta.approvalRules,
                artifacts: meta.artifacts,
                plugins: meta.plugins,
                accounts: meta.accounts,
                clockWarmupEnabled: meta.clockWarmupEnabled,
                availableModels: meta.availableModels,
                    schedules: schedules,
                capabilities: meta.capabilities
            )
        case .legacy(let data):
            do {
                return try dec.decode(MorphCodeStateSnapshot.self, from: data)
            } catch {
                Self.logError("cachedCodeWorkspace decode legacy (\(legacyMetaKey ?? source))", error)
                return nil
            }
        }
    }


    private func dropPendingCodeSlotsLocked() {
        pendingCodeState = nil
        pendingCodeMessages.removeAll()
        pendingIndexCodeThreads.removeAll()
        pendingIndexCodeMessages.removeAll()
        pendingForgetCodeThreads.removeAll()
        pendingCodeDrafts.removeAll()
        pendingCodeDraftQuotes.removeAll()
        pendingCodeThreadGroups = nil
        pendingCodeOutboxOps.removeAll()
    }

    /// Drops all cached Morph Code tables, drafts, FTS5 search entries, legacy metadata, and queued async code writes.
    /// Synchronizes with `writeQueue` so writes enqueued prior to clearing cannot drain afterward and resurrect data.
    public func clearCodeCache() throws {
        pendingLock.lock()
        codeClearEpoch &+= 1
        dropPendingCodeSlotsLocked()
        pendingLock.unlock()

        try writeQueue.sync {
            pendingLock.lock()
            codeClearEpoch &+= 1
            dropPendingCodeSlotsLocked()
            pendingLock.unlock()

            writeLock.lock()
            defer { writeLock.unlock() }
            try exec("BEGIN IMMEDIATE TRANSACTION;")
            do {
                try exec("""
                DELETE FROM code_projects;
                DELETE FROM code_threads;
                DELETE FROM code_messages;
                DELETE FROM code_schedules;
                DELETE FROM code_drafts;
                DELETE FROM code_draft_quotes;
                DELETE FROM code_thread_groups;
                DELETE FROM code_pending_outbox;
                DELETE FROM code_search_index;
                DELETE FROM code_search_index_map;
                DELETE FROM sync_meta WHERE key LIKE 'morph_code_meta:%'
                    OR key LIKE 'morph_code_msgs:%'
                    OR key IN ('morph_code_state_v1', 'morph_mac_code_state_v1');
                """)
                try exec("COMMIT;")
                notifySearchIndexChanged()
                lastCodeMetaFingerprints.removeAll()
                lastCodeProjectsFingerprints.removeAll()
                lastCodeThreadsFingerprints.removeAll()
                lastCodeSchedulesFingerprints.removeAll()
                lastCodeProjectDigestsBySource.removeAll()
                lastCodeThreadDigestsBySource.removeAll()
                lastCodeScheduleDigestsBySource.removeAll()
                lastCodeMessagesFingerprints.removeAll()
            } catch {
                try? exec("ROLLBACK;")
                throw error
            }
        }
    }


    public func cacheCodeMessages(_ messages: [CodeMessage], threadId: String) throws {
        let localEncoder = JSONEncoder()
        localEncoder.outputFormatting = [.sortedKeys]
        let encoded = try localEncoder.encode(messages)
        let digest = Self.fingerprint(encoded)
        writeLock.lock()
        defer { writeLock.unlock() }
        if lastCodeMessagesFingerprints[threadId] == digest {
            return
        }
        let json = String(decoding: encoded, as: UTF8.self)
        let updatedAt = messages.last?.createdAt ?? ""
        let fallbackTitle = String(messages.first(where: { $0.role == "user" })?.content.prefix(80) ?? "")

        let shouldPrune = codeMessagesWritesSincePrune + 1 >= Self.codeMessagePruneCadence
        var evictedThreadIds: [String] = []

        try exec("BEGIN IMMEDIATE TRANSACTION;")
        do {
            try runStatement(
                "INSERT OR REPLACE INTO code_messages (thread_id, updated_at, payload) VALUES (?, ?, ?);",
                bindings: [threadId, updatedAt, json]
            )
            // Look up cached thread metadata so the unified code_search_index keeps accurate projectId & title.
            let threadMeta = fetchCachedCodeThreadMetaLocked(threadId: threadId)
            let projectId = threadMeta?.projectId ?? ""
            let threadTitle = threadMeta?.title ?? fallbackTitle
            var searchMutated = false
            for message in messages.suffix(40) {
                let body = Self.searchableText(of: message)
                if try upsertCodeMessageSearchLocked(
                    messageId: message.id,
                    threadId: threadId,
                    projectId: projectId,
                    threadTitle: threadTitle,
                    body: body
                ) {
                    searchMutated = true
                }
            }
            if shouldPrune {
                evictedThreadIds = try pruneCodeMessagesOverflowLocked(
                    maxThreads: Self.maxCachedCodeMessageThreads,
                    maxTotalBytes: Self.maxCachedCodeMessageBytes,
                    protectingThreadId: threadId
                )
            }
            try exec("COMMIT;")
            if searchMutated {
                notifySearchIndexChanged()
            }
            for evictedId in evictedThreadIds {
                lastCodeMessagesFingerprints.removeValue(forKey: evictedId)
            }
            lastCodeMessagesFingerprints[threadId] = digest
            codeMessagesWritesSincePrune = shouldPrune ? 0 : (codeMessagesWritesSincePrune + 1)
            if !evictedThreadIds.isEmpty, hasDedicatedReadConnection, queryPragmaInt64Locked("auto_vacuum") == 2 {
                try? exec("PRAGMA incremental_vacuum(128);")
            }
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    /// Reclaims legacy `morph_code_msgs:*` meta blobs, overflow `code_messages` read-through rows,
    /// orphaned FTS rows, and dead SQLite pages.
    @discardableResult
    public func performCodeCacheMaintenance(
        maxCachedCodeMessageThreads: Int = LocalStore.maxCachedCodeMessageThreads,
        maxCachedCodeMessageBytes: Int = LocalStore.maxCachedCodeMessageBytes,
        vacuumIfReclaimableBytesAtLeast: Int = 16 * 1024 * 1024
    ) throws -> CodeCacheMaintenanceStats {
        writeLock.lock()
        defer { writeLock.unlock() }

        var removedLegacyMeta = 0
        var evictedMessages: [String] = []
        var removedOrphanSearch = 0

        try exec("BEGIN IMMEDIATE TRANSACTION;")
        do {
            removedLegacyMeta = try pruneLegacyCodeMessageMetaLocked()
            evictedMessages = try pruneCodeMessagesOverflowLocked(
                maxThreads: maxCachedCodeMessageThreads,
                maxTotalBytes: maxCachedCodeMessageBytes,
                protectingThreadId: nil
            )
            removedOrphanSearch = try pruneOrphanedCodeSearchLocked()
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }

        for evictedId in evictedMessages {
            lastCodeMessagesFingerprints.removeValue(forKey: evictedId)
        }
        if removedOrphanSearch > 0 {
            notifySearchIndexChanged()
        }

        var didVacuum = false
        if hasDedicatedReadConnection {
            let pageCount = queryPragmaInt64Locked("page_count")
            let freelistCount = queryPragmaInt64Locked("freelist_count")
            let pageSize = queryPragmaInt64Locked("page_size")
            let autoVacuumMode = queryPragmaInt64Locked("auto_vacuum")
            let freelistBytes = Int(freelistCount * pageSize)
            if pageCount > 0,
               freelistBytes >= vacuumIfReclaimableBytesAtLeast,
               freelistCount * 4 >= pageCount {
                readLock.lock()
                bgReadLock.lock()
                defer {
                    bgReadLock.unlock()
                    readLock.unlock()
                }
                try exec("PRAGMA auto_vacuum = INCREMENTAL;")
                try exec("PRAGMA wal_checkpoint(TRUNCATE);")
                try exec("VACUUM;")
                try exec("PRAGMA wal_checkpoint(TRUNCATE);")
                didVacuum = true
            } else if autoVacuumMode == 2, freelistCount > 0 {
                try? exec("PRAGMA incremental_vacuum(256);")
            }
        }

        return CodeCacheMaintenanceStats(
            removedLegacyMessageMeta: removedLegacyMeta,
            evictedCodeMessageThreads: evictedMessages.count,
            removedOrphanedSearchThreads: removedOrphanSearch,
            didVacuum: didVacuum
        )
    }

    private func queryPragmaInt64Locked(_ name: String) -> Int64 {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA \(name);", -1, &stmt, nil) == SQLITE_OK else {
            return 0
        }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int64(stmt, 0)
    }

    private func pruneLegacyCodeMessageMetaLocked() throws -> Int {
        try runStatement("DELETE FROM sync_meta WHERE key LIKE 'morph_code_msgs:%';", bindings: [])
        return Int(sqlite3_changes(db))
    }

    private func pruneCodeMessagesOverflowLocked(
        maxThreads: Int,
        maxTotalBytes: Int,
        protectingThreadId: String?
    ) throws -> [String] {
        guard maxThreads > 0, maxTotalBytes > 0 else { return [] }
        var rows: [(threadId: String, bytes: Int)] = []
        do {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(
                db,
                "SELECT thread_id, LENGTH(CAST(payload AS BLOB)) FROM code_messages ORDER BY updated_at DESC, rowid DESC;",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK else {
                throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
            }
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else {
                    throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
                }
                guard let ptr = sqlite3_column_text(stmt, 0) else { continue }
                let tid = String(cString: ptr)
                let bytes = Int(sqlite3_column_int64(stmt, 1))
                rows.append((tid, bytes))
            }
        }
        guard !rows.isEmpty else { return [] }

        var keptCount = 0
        var keptBytes = 0
        var evicted: [String] = []
        for row in rows {
            if let protectingThreadId, row.threadId == protectingThreadId {
                keptCount += 1
                keptBytes += row.bytes
                continue
            }
            let fitsCount = keptCount < maxThreads
            let fitsBudget = keptCount == 0 || (keptBytes + row.bytes <= maxTotalBytes)
            if fitsCount && fitsBudget {
                keptCount += 1
                keptBytes += row.bytes
            } else {
                evicted.append(row.threadId)
            }
        }
        guard !evicted.isEmpty else { return [] }
        for tid in evicted {
            try runStatement("DELETE FROM code_messages WHERE thread_id = ?;", bindings: [tid])
        }
        return evicted
    }

    private func pruneOrphanedCodeSearchLocked() throws -> Int {
        var countStmt: OpaquePointer?
        defer { sqlite3_finalize(countStmt) }
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM code_threads LIMIT 1;", -1, &countStmt, nil) == SQLITE_OK else {
            return 0
        }
        guard sqlite3_step(countStmt) == SQLITE_ROW else {
            // No cached threads yet; avoid clearing FTS index before initial sync.
            return 0
        }

        var orphanThreadIds: [String] = []
        do {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = """
            SELECT DISTINCT m.thread_id
            FROM code_search_index_map m
            LEFT JOIN code_threads t ON t.id = m.thread_id
            WHERE t.id IS NULL;
            """
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
            }
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else {
                    throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
                }
                if let ptr = sqlite3_column_text(stmt, 0) {
                    orphanThreadIds.append(String(cString: ptr))
                }
            }
        }
        var removed = 0
        for tid in orphanThreadIds {
            if try deleteCodeSearchThreadLocked(threadId: tid) {
                removed += 1
            }
        }
        return removed
    }

    public func cachedCodeMessages(threadId: String) throws -> [CodeMessage] {
        let rawData: Data? = try withReadDB { handle, _ in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(handle, "SELECT payload FROM code_messages WHERE thread_id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(handle)))
            }
            sqlite3_bind_text(stmt, 1, threadId, -1, sqliteTransient)
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                if let ptr = sqlite3_column_blob(stmt, 0) {
                    let count = Int(sqlite3_column_bytes(stmt, 0))
                    return Data(bytes: ptr, count: count)
                }
                return nil
            }
            guard rc == SQLITE_DONE else {
                throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(handle)))
            }
            guard let json = try fetchMeta(key: "morph_code_msgs:\(threadId)", on: handle) else {
                return nil
            }
            return Data(json.utf8)
        }
        guard let rawData else { return [] }
        do {
            return try JSONDecoder().decode([CodeMessage].self, from: rawData)
        } catch {
            Self.logError("cachedCodeMessages decode (\(threadId))", error)
            return []
        }
    }

    /// Drops a deleted thread's conversation and search entries from the device.
    public func forgetCodeMessages(threadId: String) throws {
        let draftKey = CodeComposerDraftKey.thread(threadId)
        func dropThreadPendingSlotsLocked() {
            pendingCodeMessages.removeValue(forKey: threadId)
            pendingIndexCodeThreads.removeValue(forKey: threadId)
            pendingIndexCodeMessages.removeValue(forKey: threadId)
            pendingCodeDrafts.removeValue(forKey: threadId)
            pendingCodeDrafts.removeValue(forKey: draftKey)
            pendingCodeDraftQuotes.removeValue(forKey: threadId)
            pendingCodeDraftQuotes.removeValue(forKey: draftKey)
            pendingForgetCodeThreads.remove(threadId)
        }
        pendingLock.lock()
        dropThreadPendingSlotsLocked()
        pendingLock.unlock()

        try writeQueue.sync {
            pendingLock.lock()
            dropThreadPendingSlotsLocked()
            pendingLock.unlock()
            try forgetCodeMessagesDirect(threadId: threadId)
        }
    }

    private func forgetCodeMessagesDirect(threadId: String) throws {
        let draftKey = CodeComposerDraftKey.thread(threadId)
        writeLock.lock()
        defer { writeLock.unlock() }
        try exec("BEGIN IMMEDIATE TRANSACTION;")
        do {
            try runStatement("DELETE FROM code_messages WHERE thread_id = ?;", bindings: [threadId])
            try runStatement("DELETE FROM sync_meta WHERE key = ?;", bindings: ["morph_code_msgs:\(threadId)"])
            _ = try deleteCodeSearchThreadLocked(threadId: threadId)
            try runStatement("DELETE FROM code_drafts WHERE draft_key IN (?, ?);", bindings: [threadId, draftKey])
            try runStatement("DELETE FROM code_draft_quotes WHERE draft_key IN (?, ?);", bindings: [threadId, draftKey])
            try exec("COMMIT;")
            notifySearchIndexChanged()
            lastCodeMessagesFingerprints.removeValue(forKey: threadId)
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    // MARK: - Per-thread composer drafts

    /// Loads all persisted composer drafts from SQLite over the dedicated WAL reader connection.
    public func loadAllCodeDrafts() throws -> [String: String] {
        try withReadDB { handle, _ in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(handle, "SELECT draft_key, text FROM code_drafts;", -1, &stmt, nil) == SQLITE_OK else {
                throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(handle)))
            }
            var drafts: [String: String] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                let key = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                let text = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                if !key.isEmpty && !text.isEmpty {
                    drafts[key] = text
                }
            }
            return drafts
        }
    }

    /// Loads a single persisted composer draft over the dedicated WAL reader connection.
    public func loadCodeDraft(key: String) throws -> String? {
        try withReadDB { handle, _ in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(handle, "SELECT text FROM code_drafts WHERE draft_key = ?;", -1, &stmt, nil) == SQLITE_OK else {
                throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(handle)))
            }
            sqlite3_bind_text(stmt, 1, key, -1, sqliteTransient)
            if sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) {
                return String(cString: cStr)
            }
            return nil
        }
    }

    /// Persists a composer draft synchronously, deleting the row when `text` is empty.
    public func saveCodeDraft(key: String, text: String) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        if text.isEmpty {
            try runStatement("DELETE FROM code_drafts WHERE draft_key = ?;", bindings: [key])
        } else {
            let now = isoFormatter.string(from: Date())
            try runStatement(
                "INSERT OR REPLACE INTO code_drafts (draft_key, text, updated_at) VALUES (?, ?, ?);",
                bindings: [key, text, now]
            )
        }
    }

    /// Schedules composer draft persistence off `@MainActor` with latest-wins coalescing per key.
    public func saveCodeDraftAsync(key: String, text: String) {
        pendingLock.lock()
        pendingCodeDrafts[key] = text
        scheduleDrainLocked()
        pendingLock.unlock()
    }

    /// Loads the passages quoted in every persisted composer draft over the dedicated WAL reader connection.
    public func loadAllCodeDraftQuotes() throws -> [String: [CodeQuote]] {
        try withReadDB { handle, _ in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(handle, "SELECT draft_key, payload FROM code_draft_quotes;", -1, &stmt, nil) == SQLITE_OK else {
                throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(handle)))
            }
            var quotesByKey: [String: [CodeQuote]] = [:]
            let decoder = JSONDecoder()
            while sqlite3_step(stmt) == SQLITE_ROW {
                let key = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                let payload = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                guard !key.isEmpty,
                      let quotes = try? decoder.decode([CodeQuote].self, from: Data(payload.utf8)),
                      !quotes.isEmpty else { continue }
                quotesByKey[key] = quotes
            }
            return quotesByKey
        }
    }

    /// Persists a composer draft's quoted passages synchronously, deleting the row when there are none.
    public func saveCodeDraftQuotes(key: String, quotes: [CodeQuote]) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        if quotes.isEmpty {
            try runStatement("DELETE FROM code_draft_quotes WHERE draft_key = ?;", bindings: [key])
        } else {
            let payload = String(decoding: try JSONEncoder().encode(quotes), as: UTF8.self)
            let now = isoFormatter.string(from: Date())
            try runStatement(
                "INSERT OR REPLACE INTO code_draft_quotes (draft_key, payload, updated_at) VALUES (?, ?, ?);",
                bindings: [key, payload, now]
            )
        }
    }

    /// Schedules persisting a composer draft's quoted passages off `@MainActor`, latest-wins per key.
    public func saveCodeDraftQuotesAsync(key: String, quotes: [CodeQuote]) {
        pendingLock.lock()
        pendingCodeDraftQuotes[key] = quotes
        scheduleDrainLocked()
        pendingLock.unlock()
    }


    // MARK: - Async coalescing cache writers

    public func cacheCodeStateAsync(_ snapshot: MorphCodeStateSnapshot) {
        pendingLock.lock()
        pendingCodeState = snapshot
        scheduleDrainLocked()
        pendingLock.unlock()
    }

    public func cacheMacCodeStateAsync(_ snapshot: MorphCodeStateSnapshot) {
        cacheCodeStateAsync(snapshot)
    }

    public func cacheCodeMessagesAsync(_ messages: [CodeMessage], threadId: String) {
        pendingLock.lock()
        pendingForgetCodeThreads.remove(threadId)
        pendingCodeMessages[threadId] = messages
        scheduleDrainLocked()
        pendingLock.unlock()
    }

    public func replaceCodeThreadGroupsAsync(_ groups: [CodeThreadGroup]) {
        pendingLock.lock()
        pendingCodeThreadGroups = groups
        scheduleDrainLocked()
        pendingLock.unlock()
    }

    public func saveCodePendingOutboxItemAsync(_ item: CodePendingOutboxItem) {
        pendingLock.lock()
        pendingCodeOutboxOps[item.id] = .save(item)
        scheduleDrainLocked()
        pendingLock.unlock()
    }

    public func deleteCodePendingOutboxItemAsync(id: String) {
        pendingLock.lock()
        pendingCodeOutboxOps[id] = .delete(id: id)
        scheduleDrainLocked()
        pendingLock.unlock()
    }

    public func indexCodeThreadsAsync(_ threads: [CodeThread]) {
        guard !threads.isEmpty else { return }
        pendingLock.lock()
        for thread in threads {
            pendingForgetCodeThreads.remove(thread.id)
            pendingIndexCodeThreads[thread.id] = thread
        }
        scheduleDrainLocked()
        pendingLock.unlock()
    }

    public func indexCodeMessagesAsync(threadId: String, projectId: String, threadTitle: String, messages: [CodeMessage]) {
        guard !messages.isEmpty else { return }
        pendingLock.lock()
        pendingForgetCodeThreads.remove(threadId)
        pendingIndexCodeMessages[threadId] = (projectId: projectId, threadTitle: threadTitle, messages: messages)
        scheduleDrainLocked()
        pendingLock.unlock()
    }

    public func forgetCodeThreadAsync(threadId: String) {
        let draftKey = CodeComposerDraftKey.thread(threadId)
        pendingLock.lock()
        pendingCodeMessages.removeValue(forKey: threadId)
        pendingIndexCodeThreads.removeValue(forKey: threadId)
        pendingIndexCodeMessages.removeValue(forKey: threadId)
        pendingCodeDrafts.removeValue(forKey: threadId)
        pendingCodeDrafts.removeValue(forKey: draftKey)
        pendingCodeDraftQuotes.removeValue(forKey: threadId)
        pendingCodeDraftQuotes.removeValue(forKey: draftKey)
        pendingForgetCodeThreads.insert(threadId)
        scheduleDrainLocked()
        pendingLock.unlock()
    }

    private func scheduleDrainLocked() {
        guard !drainScheduled else { return }
        drainScheduled = true
        writeQueue.async { [weak self] in
            self?.drainPendingWrites()
        }
    }

    private func isBatchValid(codeEpoch: UInt64) -> Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return codeClearEpoch == codeEpoch
    }

    private func runLogged(_ label: String, _ work: () throws -> Void) {
        do {
            try work()
        } catch {
            Self.logError("drainPendingWrites \(label)", error)
        }
    }

    private func drainPendingWrites() {
        while true {
            pendingLock.lock()
            let batchCodeEpoch = codeClearEpoch
            let localCode = pendingCodeState
            pendingCodeState = nil
            let messages = pendingCodeMessages
            pendingCodeMessages.removeAll(keepingCapacity: true)
            let forgets = pendingForgetCodeThreads
            pendingForgetCodeThreads.removeAll(keepingCapacity: true)
            let drafts = pendingCodeDrafts
            pendingCodeDrafts.removeAll(keepingCapacity: true)
            let draftQuotes = pendingCodeDraftQuotes
            pendingCodeDraftQuotes.removeAll(keepingCapacity: true)
            let codeThreadGroups = pendingCodeThreadGroups
            pendingCodeThreadGroups = nil
            let codeOutboxOps = pendingCodeOutboxOps
            pendingCodeOutboxOps.removeAll(keepingCapacity: true)
            if localCode != nil || !messages.isEmpty || !forgets.isEmpty || !drafts.isEmpty
                || !draftQuotes.isEmpty || codeThreadGroups != nil || !codeOutboxOps.isEmpty {
                pendingLock.unlock()

                for threadId in forgets where isBatchValid(codeEpoch: batchCodeEpoch) {
                    runLogged("forgetCodeMessages(\(threadId))") { try forgetCodeMessagesDirect(threadId: threadId) }
                }
                if let localCode, isBatchValid(codeEpoch: batchCodeEpoch) {
                    runLogged("cacheCodeState") { try cacheCodeState(localCode) }
                }
                for (threadId, threadMessages) in messages where isBatchValid(codeEpoch: batchCodeEpoch) {
                    runLogged("cacheCodeMessages(\(threadId))") { try cacheCodeMessages(threadMessages, threadId: threadId) }
                }
                for (key, text) in drafts where isBatchValid(codeEpoch: batchCodeEpoch) {
                    runLogged("saveCodeDraft(\(key))") { try saveCodeDraft(key: key, text: text) }
                }
                for (key, quotes) in draftQuotes where isBatchValid(codeEpoch: batchCodeEpoch) {
                    runLogged("saveCodeDraftQuotes(\(key))") { try saveCodeDraftQuotes(key: key, quotes: quotes) }
                }
                if let codeThreadGroups, isBatchValid(codeEpoch: batchCodeEpoch) {
                    runLogged("replaceCodeThreadGroups") { try replaceCodeThreadGroupsLockedWrite(codeThreadGroups) }
                }
                for (_, op) in codeOutboxOps where isBatchValid(codeEpoch: batchCodeEpoch) {
                    switch op {
                    case .save(let item):
                        runLogged("saveCodePendingOutboxItem(\(item.id))") { try saveCodePendingOutboxItemLockedWrite(item) }
                    case .delete(let id):
                        runLogged("deleteCodePendingOutboxItem(\(id))") { try deleteCodePendingOutboxItemLockedWrite(id: id) }
                    }
                }
                continue
            }

            // Heavy Code FTS5 indexing runs last, yielding one thread at a time so interactive writes preempt.
            let indexThreads = Array(pendingIndexCodeThreads.values)
            pendingIndexCodeThreads.removeAll(keepingCapacity: true)
            var indexMessageItem: (threadId: String, entry: (projectId: String, threadTitle: String, messages: [CodeMessage]))? = nil
            if indexThreads.isEmpty,
               let firstThreadId = pendingIndexCodeMessages.keys.first,
               let entry = pendingIndexCodeMessages.removeValue(forKey: firstThreadId) {
                indexMessageItem = (firstThreadId, entry)
            }
            if indexThreads.isEmpty && indexMessageItem == nil {
                drainScheduled = false
                pendingLock.unlock()
                return
            }
            pendingLock.unlock()

            if !indexThreads.isEmpty, isBatchValid(codeEpoch: batchCodeEpoch) {
                runLogged("indexCodeThreads") { try indexCodeThreads(indexThreads) }
            }
            if let item = indexMessageItem, isBatchValid(codeEpoch: batchCodeEpoch) {
                runLogged("indexCodeMessages(\(item.threadId))") {
                    try indexCodeMessages(
                        threadId: item.threadId,
                        projectId: item.entry.projectId,
                        threadTitle: item.entry.threadTitle,
                        messages: item.entry.messages
                    )
                }
            }
        }
    }

    public func flushAsyncWrites() {
        writeQueue.sync {
            drainPendingWrites()
        }
    }

    public func flushAsyncWritesAsync() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writeQueue.async { [weak self] in
                self?.drainPendingWrites()
                continuation.resume()
            }
        }
    }


    // MARK: - Morph Code search

    /// Shared thread search body formatter used by both `cacheCodeWorkspace` and `indexCodeThreads` so both paths
    /// produce identical `bodyHash` digests (preventing FTS5 thrashing and keeping project name/path searchable).
    private static func codeThreadSearchBody(
        thread: CodeThread,
        project: CodeProject?,
        source: String?
    ) -> String {
        let sourceLabel: String
        if let source {
            sourceLabel = source == "local" ? L("Local Mac") : L("Cloud")
        } else {
            sourceLabel = thread.executionTarget == .local ? L("Local Mac") : L("Cloud")
        }
        return [
            thread.title,
            project?.name ?? "",
            project?.workspacePath ?? "",
            thread.branch ?? "",
            thread.baseBranch ?? "",
            thread.model,
            sourceLabel,
        ]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func fetchCachedCodeProjectLookupLocked() -> (bySourceAndId: [String: [String: CodeProject]], anyById: [String: CodeProject]) {
        var bySourceAndId: [String: [String: CodeProject]] = [:]
        var anyById: [String: CodeProject] = [:]
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT source, id, payload FROM code_projects;", -1, &stmt, nil) == SQLITE_OK else {
            return ([:], [:])
        }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let sourcePtr = sqlite3_column_text(stmt, 0),
                  let idPtr = sqlite3_column_text(stmt, 1),
                  let payloadPtr = sqlite3_column_blob(stmt, 2) else { continue }
            let source = String(cString: sourcePtr)
            let id = String(cString: idPtr)
            let count = Int(sqlite3_column_bytes(stmt, 2))
            let data = Data(bytes: payloadPtr, count: count)
            if let project = try? decoder.decode(CodeProject.self, from: data) {
                bySourceAndId[source, default: [:]][id] = project
                if anyById[id] == nil {
                    anyById[id] = project
                }
            }
        }
        return (bySourceAndId, anyById)
    }

    private func fetchCachedCodeThreadSourcesLocked() -> [String: String] {
        var result: [String: String] = [:]
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT id, source FROM code_threads;", -1, &stmt, nil) == SQLITE_OK else {
            return [:]
        }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idPtr = sqlite3_column_text(stmt, 0),
                  let sourcePtr = sqlite3_column_text(stmt, 1) else { continue }
            let id = String(cString: idPtr)
            if result[id] == nil {
                result[id] = String(cString: sourcePtr)
            }
        }
        return result
    }

    /// Indexes threads by title, project, branch and model. A renamed thread's messages take its new title. Matching
    /// reads the body column only, so a thread's title is in its own body and a message's row carries the thread's
    /// title for display without every message matching a word of the title.
    public func indexCodeThreads(_ threads: [CodeThread]) throws {
        guard !threads.isEmpty else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        let projectLookup = fetchCachedCodeProjectLookupLocked()
        let threadSources = projectLookup.anyById.isEmpty ? [:] : fetchCachedCodeThreadSourcesLocked()
        var mutated = false
        try inTransactionLocked {
            for thread in threads {
                if thread.isHiddenChild {
                    if try deleteCodeSearchThreadLocked(threadId: thread.id) {
                        mutated = true
                    }
                    continue
                }
                let source = threadSources[thread.id]
                let project = source.flatMap { projectLookup.bySourceAndId[$0]?[thread.projectId] }
                    ?? projectLookup.anyById[thread.projectId]
                let body = Self.codeThreadSearchBody(thread: thread, project: project, source: source)
                if try upsertCodeThreadSearchLocked(
                    threadId: thread.id,
                    projectId: thread.projectId,
                    title: thread.title,
                    body: body
                ) {
                    mutated = true
                }
            }
        }
        if mutated {
            notifySearchIndexChanged()
        }
    }

    /// Indexes a thread's messages: their text, and the titles and commands of their steps. A message indexed before
    /// is replaced, so pages of a conversation can be indexed as they arrive.
    public func indexCodeMessages(threadId: String, projectId: String, threadTitle: String, messages: [CodeMessage]) throws {
        guard !messages.isEmpty else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        var mutated = false
        try inTransactionLocked {
            for message in messages {
                let body = Self.searchableText(of: message)
                if try upsertCodeMessageSearchLocked(
                    messageId: message.id,
                    threadId: threadId,
                    projectId: projectId,
                    threadTitle: threadTitle,
                    body: body
                ) {
                    mutated = true
                }
            }
        }
        if mutated {
            notifySearchIndexChanged()
        }
    }

    /// Drops a deleted thread and its messages from search.
    public func removeCodeThreadFromSearch(threadId: String) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        var mutated = false
        try inTransactionLocked {
            mutated = try deleteCodeSearchThreadLocked(threadId: threadId)
        }
        if mutated {
            notifySearchIndexChanged()
        }
    }

    /// Finds threads and messages whose words start with each word of the query, best matches first. Punctuation such
    /// as `foo.bar`, `C++` or a stray quote never reaches FTS5 as syntax.
    public func searchCode(query: String, limit: Int = 30) throws -> [CodeSearchHit] {
        guard let ftsQuery = Self.ftsPrefixQuery(query, column: "body"), limit > 0 else { return [] }
        return try withReadDB { handle, _ in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = """
            SELECT entity_id, thread_id, project_id, kind, title, substr(body, 1, 240),
                   snippet(code_search_index, 5, '', '', '…', 16)
            FROM code_search_index
            WHERE code_search_index MATCH ?
            ORDER BY bm25(code_search_index), kind DESC
            LIMIT ?;
            """
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(handle)))
            }
            sqlite3_bind_text(stmt, 1, ftsQuery, -1, sqliteTransient)
            sqlite3_bind_int(stmt, 2, Int32(min(limit, Int(Int32.max))))

            func column(_ index: Int32) -> String {
                sqlite3_column_text(stmt, index).map { String(cString: $0) } ?? ""
            }
            var hits: [CodeSearchHit] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else {
                    throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(handle)))
                }
                let body = column(5)
                let snippet = column(6).trimmingCharacters(in: .whitespacesAndNewlines)
                hits.append(
                    CodeSearchHit(
                        id: column(0),
                        threadId: column(1),
                        projectId: column(2),
                        kind: column(3),
                        title: column(4),
                        snippet: snippet.isEmpty ? String(body.prefix(160)) : snippet
                    )
                )
            }
            return hits
        }
    }

    static func ftsPrefixQuery(_ query: String, column: String? = nil) -> String? {
        let filter = column.map { "\($0) : " } ?? ""
        let terms = query
            .split(whereSeparator: { $0.isWhitespace })
            .filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }
            .map { term in "\(filter)\"\(term.replacingOccurrences(of: "\"", with: "\"\""))\"*" }
        return terms.isEmpty ? nil : terms.joined(separator: " AND ")
    }

    private static func searchableText(of message: CodeMessage) -> String {
        if message.isCompactionMarker { return "" }
        var parts = [message.content]
        for block in message.blocks ?? [] {
            if let title = block.title, !title.isEmpty { parts.append(title) }
            if let command = block.command, !command.isEmpty { parts.append(command) }
        }
        let text = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > 20_000 ? String(text.prefix(20_000)) : text
    }

    /// Executes `searchCode(query:limit:)` off the caller's actor.
    public func searchCodeAsync(query: String, limit: Int = 30) async throws -> [CodeSearchHit] {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) { [self] () throws -> [CodeSearchHit] in
            try Task.checkCancellation()
            return try self.searchCode(query: query, limit: limit)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: - Code thread groups (ENG-7627)

    public func replaceCodeThreadGroups(_ groups: [CodeThreadGroup]) throws {
        pendingLock.lock()
        pendingCodeThreadGroups = nil
        pendingLock.unlock()
        try replaceCodeThreadGroupsLockedWrite(groups)
    }

    private func replaceCodeThreadGroupsLockedWrite(_ groups: [CodeThreadGroup]) throws {
        let encoder = JSONEncoder()
        let rows = try groups.map { group -> (String, String, String, String) in
            let json = String(decoding: try encoder.encode(group), as: UTF8.self)
            return (group.id, json, String(group.sortOrder), group.createdAt)
        }
        writeLock.lock()
        defer { writeLock.unlock() }
        try exec("BEGIN IMMEDIATE TRANSACTION;")
        do {
            try runStatement("DELETE FROM code_thread_groups;", bindings: [])
            for row in rows {
                try runStatement(
                    "INSERT OR REPLACE INTO code_thread_groups (id, payload_json, sort_order, created_at) VALUES (?, ?, CAST(? AS INTEGER), ?);",
                    bindings: [row.0, row.1, row.2, row.3]
                )
            }
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    public func loadCodeThreadGroups() throws -> [CodeThreadGroup] {
        try withReadDB { handle, dec in
            try fetchPayloads(
                sql: "SELECT payload_json FROM code_thread_groups ORDER BY sort_order ASC, created_at ASC, id ASC;",
                as: CodeThreadGroup.self,
                on: handle,
                using: dec
            )
        }
    }

    /// Persists a Morph Code send/steer/queue that has not been acknowledged yet, so it survives relaunch.
    public func saveCodePendingOutboxItem(_ item: CodePendingOutboxItem) throws {
        pendingLock.lock()
        pendingCodeOutboxOps.removeValue(forKey: item.id)
        pendingLock.unlock()
        try saveCodePendingOutboxItemLockedWrite(item)
    }

    private func saveCodePendingOutboxItemLockedWrite(_ item: CodePendingOutboxItem) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(item)
        guard let json = String(data: data, encoding: .utf8) else {
            throw LocalStoreError.sqlFailed("code_pending_outbox: payload is not UTF-8")
        }
        writeLock.lock()
        defer { writeLock.unlock() }
        try runStatement(
            "INSERT OR REPLACE INTO code_pending_outbox (id, thread_id, payload_json, created_at) VALUES (?, ?, ?, ?);",
            bindings: [item.id, item.threadId, json, String(item.createdAt.timeIntervalSince1970)]
        )
    }

    public func deleteCodePendingOutboxItem(id: String) throws {
        pendingLock.lock()
        pendingCodeOutboxOps.removeValue(forKey: id)
        pendingLock.unlock()
        try deleteCodePendingOutboxItemLockedWrite(id: id)
    }

    private func deleteCodePendingOutboxItemLockedWrite(id: String) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try runStatement("DELETE FROM code_pending_outbox WHERE id = ?;", bindings: [id])
    }

    /// Every pending Morph Code outbox item, oldest first.
    public func loadCodePendingOutboxItems() throws -> [CodePendingOutboxItem] {
        let rows: [String] = try withReadDB { handle, _ in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(
                handle,
                "SELECT payload_json FROM code_pending_outbox ORDER BY created_at ASC, id ASC;",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK else {
                throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(handle)))
            }
            var rows: [String] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else {
                    throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(handle)))
                }
                rows.append(sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "")
            }
            return rows
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try rows.map { try decoder.decode(CodePendingOutboxItem.self, from: Data($0.utf8)) }
    }

    private func migrateFTS5MapsIfNeededLocked() throws {
        if try fetchMeta(key: "fts5_map_code_v1", on: db) != "1" {
            try exec("BEGIN IMMEDIATE TRANSACTION;")
            do {
                try exec("DELETE FROM code_search_index_map;")
                var rows: [(rowId: Int64, entityId: String, threadId: String, projectId: String, kind: String, title: String, body: String)] = []
                do {
                    var stmt: OpaquePointer?
                    defer { sqlite3_finalize(stmt) }
                    guard sqlite3_prepare_v2(
                        db,
                        "SELECT rowid, entity_id, thread_id, project_id, kind, title, body FROM code_search_index ORDER BY rowid DESC;",
                        -1,
                        &stmt,
                        nil
                    ) == SQLITE_OK else {
                        throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
                    }
                    while true {
                        let rc = sqlite3_step(stmt)
                        if rc == SQLITE_DONE { break }
                        guard rc == SQLITE_ROW else {
                            throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
                        }
                        rows.append((
                            rowId: sqlite3_column_int64(stmt, 0),
                            entityId: sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
                            threadId: sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "",
                            projectId: sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? "",
                            kind: sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? "",
                            title: sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? "",
                            body: sqlite3_column_text(stmt, 6).map { String(cString: $0) } ?? ""
                        ))
                    }
                }
                var seenKeys = Set<String>()
                for row in rows {
                    let key = "\(row.kind)\u{1f}\(row.entityId)"
                    if seenKeys.insert(key).inserted {
                        try upsertCodeSearchMapRowLocked(
                            kind: row.kind,
                            entityId: row.entityId,
                            threadId: row.threadId,
                            projectId: row.projectId,
                            title: row.title,
                            bodyHash: Self.fingerprintBase64(row.body),
                            ftsRowId: row.rowId
                        )
                    } else {
                        try deleteFTSRowLocked(table: "code_search_index", rowId: row.rowId)
                    }
                }
                try upsertMetaLocked(key: "fts5_map_code_v1", value: "1")
                try exec("COMMIT;")
            } catch {
                try? exec("ROLLBACK;")
                throw error
            }
        }
    }

    private func deleteFTSRowLocked(table: String, rowId: Int64) throws {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "DELETE FROM \(table) WHERE rowid = ?;", -1, &stmt, nil) == SQLITE_OK else {
            throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(stmt, 1, rowId)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func updateCodeSearchMessageRowLocked(rowId: Int64, title: String, projectId: String) throws {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(
            db,
            "UPDATE code_search_index SET title = ?, project_id = ? WHERE rowid = ?;",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK else {
            throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(stmt, 1, title, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, projectId, -1, sqliteTransient)
        sqlite3_bind_int64(stmt, 3, rowId)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func fetchCodeSearchMapRowLocked(
        kind: String,
        entityId: String
    ) throws -> (threadId: String, projectId: String, title: String, bodyHash: String, ftsRowId: Int64)? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(
            db,
            "SELECT thread_id, project_id, title, body_hash, fts_rowid FROM code_search_index_map WHERE kind = ? AND entity_id = ?;",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK else {
            throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(stmt, 1, kind, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, entityId, -1, sqliteTransient)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else {
            throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        return (
            threadId: sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
            projectId: sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
            title: sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "",
            bodyHash: sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? "",
            ftsRowId: sqlite3_column_int64(stmt, 4)
        )
    }

    private func upsertCodeSearchMapRowLocked(
        kind: String,
        entityId: String,
        threadId: String,
        projectId: String,
        title: String,
        bodyHash: String,
        ftsRowId: Int64
    ) throws {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(
            db,
            "INSERT OR REPLACE INTO code_search_index_map (kind, entity_id, thread_id, project_id, title, body_hash, fts_rowid) VALUES (?, ?, ?, ?, ?, ?, ?);",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK else {
            throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(stmt, 1, kind, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, entityId, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 3, threadId, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 4, projectId, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 5, title, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 6, bodyHash, -1, sqliteTransient)
        sqlite3_bind_int64(stmt, 7, ftsRowId)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func upsertCodeThreadSearchLocked(threadId: String, projectId: String, title: String, body: String) throws -> Bool {
        let bodyHash = Self.fingerprintBase64(body)
        var mutated = false
        let existing = try fetchCodeSearchMapRowLocked(kind: "thread", entityId: threadId)
        if existing == nil || existing?.projectId != projectId || existing?.title != title || existing?.bodyHash != bodyHash {
            if let oldRowId = existing?.ftsRowId {
                try deleteFTSRowLocked(table: "code_search_index", rowId: oldRowId)
            }
            try runStatement(
                "INSERT INTO code_search_index (entity_id, thread_id, project_id, kind, title, body) VALUES (?, ?, ?, 'thread', ?, ?);",
                bindings: [threadId, threadId, projectId, title, body]
            )
            let newRowId = sqlite3_last_insert_rowid(db)
            try upsertCodeSearchMapRowLocked(
                kind: "thread",
                entityId: threadId,
                threadId: threadId,
                projectId: projectId,
                title: title,
                bodyHash: bodyHash,
                ftsRowId: newRowId
            )
            mutated = true
        }

        // Update any message rows for this thread whose title or projectId drifted, using the indexed companion table.
        var staleMessages: [(entityId: String, ftsRowId: Int64)] = []
        do {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(
                db,
                "SELECT entity_id, fts_rowid FROM code_search_index_map WHERE thread_id = ? AND kind = 'message' AND (title != ? OR project_id != ?);",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK else {
                throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
            }
            sqlite3_bind_text(stmt, 1, threadId, -1, sqliteTransient)
            sqlite3_bind_text(stmt, 2, title, -1, sqliteTransient)
            sqlite3_bind_text(stmt, 3, projectId, -1, sqliteTransient)
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else {
                    throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
                }
                if let ptr = sqlite3_column_text(stmt, 0) {
                    staleMessages.append((entityId: String(cString: ptr), ftsRowId: sqlite3_column_int64(stmt, 1)))
                }
            }
        }
        for stale in staleMessages {
            try updateCodeSearchMessageRowLocked(rowId: stale.ftsRowId, title: title, projectId: projectId)
            try runStatement(
                "UPDATE code_search_index_map SET title = ?, project_id = ? WHERE kind = 'message' AND entity_id = ?;",
                bindings: [title, projectId, stale.entityId]
            )
            mutated = true
        }
        return mutated
    }

    private func upsertCodeMessageSearchLocked(
        messageId: String,
        threadId: String,
        projectId: String,
        threadTitle: String,
        body: String
    ) throws -> Bool {
        let existing = try fetchCodeSearchMapRowLocked(kind: "message", entityId: messageId)
        guard !body.isEmpty else {
            if let existing {
                try deleteFTSRowLocked(table: "code_search_index", rowId: existing.ftsRowId)
                try runStatement(
                    "DELETE FROM code_search_index_map WHERE kind = 'message' AND entity_id = ?;",
                    bindings: [messageId]
                )
                return true
            }
            return false
        }
        let bodyHash = Self.fingerprintBase64(body)
        if let existing,
           existing.threadId == threadId,
           existing.projectId == projectId,
           existing.title == threadTitle,
           existing.bodyHash == bodyHash {
            return false
        }
        if let oldRowId = existing?.ftsRowId {
            try deleteFTSRowLocked(table: "code_search_index", rowId: oldRowId)
        }
        try runStatement(
            "INSERT INTO code_search_index (entity_id, thread_id, project_id, kind, title, body) VALUES (?, ?, ?, 'message', ?, ?);",
            bindings: [messageId, threadId, projectId, threadTitle, body]
        )
        let newRowId = sqlite3_last_insert_rowid(db)
        try upsertCodeSearchMapRowLocked(
            kind: "message",
            entityId: messageId,
            threadId: threadId,
            projectId: projectId,
            title: threadTitle,
            bodyHash: bodyHash,
            ftsRowId: newRowId
        )
        return true
    }

    private func deleteCodeSearchThreadLocked(threadId: String) throws -> Bool {
        var rowIds: [Int64] = []
        do {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(
                db,
                "SELECT fts_rowid FROM code_search_index_map WHERE thread_id = ?;",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK else {
                throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
            }
            sqlite3_bind_text(stmt, 1, threadId, -1, sqliteTransient)
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else {
                    throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
                }
                rowIds.append(sqlite3_column_int64(stmt, 0))
            }
        }
        guard !rowIds.isEmpty else { return false }
        for rowId in rowIds {
            try deleteFTSRowLocked(table: "code_search_index", rowId: rowId)
        }
        try runStatement("DELETE FROM code_search_index_map WHERE thread_id = ?;", bindings: [threadId])
        return true
    }

    private func fetchCachedCodeThreadMetaLocked(threadId: String) -> (projectId: String, title: String)? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT project_id, payload FROM code_threads WHERE id = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        sqlite3_bind_text(stmt, 1, threadId, -1, sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let projectId = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
        if let ptr = sqlite3_column_blob(stmt, 1) {
            let count = Int(sqlite3_column_bytes(stmt, 1))
            let data = Data(bytes: ptr, count: count)
            if let thread = try? decoder.decode(CodeThread.self, from: data) {
                return (projectId: thread.projectId, title: thread.title)
            }
        }
        return (projectId: projectId, title: "")
    }

    private func inTransactionLocked(searchIndexChanged: Bool = false, _ body: () throws -> Void) throws {
        try exec("SAVEPOINT code_search;")
        do {
            try body()
            try exec("RELEASE SAVEPOINT code_search;")
            if searchIndexChanged { notifySearchIndexChanged() }
        } catch {
            try? exec("ROLLBACK TO SAVEPOINT code_search;")
            try? exec("RELEASE SAVEPOINT code_search;")
            throw error
        }
    }

    private func fetchMetaLocked(key: String) throws -> String? {
        try fetchMeta(key: key, on: db)
    }

    private func fetchMeta(key: String, on handle: OpaquePointer?) throws -> String? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(handle, "SELECT value FROM sync_meta WHERE key = ?;", -1, &stmt, nil) == SQLITE_OK else {
            throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(handle)))
        }
        sqlite3_bind_text(stmt, 1, key, -1, sqliteTransient)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW {
            return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
        }
        guard rc == SQLITE_DONE else {
            throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(handle)))
        }
        return nil
    }

    private func upsertMetaLocked(key: String, value: String) throws {
        try runStatement(
            "INSERT OR REPLACE INTO sync_meta (key, value) VALUES (?, ?);",
            bindings: [key, value]
        )
    }

    private func runStatement(_ sql: String, bindings: [String]) throws {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        for (idx, value) in bindings.enumerated() {
            sqlite3_bind_text(stmt, Int32(idx + 1), value, -1, sqliteTransient)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func fetchRawPayloads(
        sql: String,
        bind: [String] = [],
        on handle: OpaquePointer?
    ) throws -> [Data] {
        let target = handle ?? db
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(target, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(target)))
        }
        for (idx, value) in bind.enumerated() {
            sqlite3_bind_text(stmt, Int32(idx + 1), value, -1, sqliteTransient)
        }
        var rows: [Data] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(target)))
            }
            if let ptr = sqlite3_column_blob(stmt, 0) {
                let count = Int(sqlite3_column_bytes(stmt, 0))
                rows.append(Data(bytes: ptr, count: count))
            }
        }
        return rows
    }

    private static func decodePayloads<T: Decodable>(
        _ blobs: [Data],
        as type: T.Type,
        context: String,
        using dec: JSONDecoder = JSONDecoder()
    ) -> [T] {
        var results: [T] = []
        results.reserveCapacity(blobs.count)
        for data in blobs {
            do {
                results.append(try dec.decode(T.self, from: data))
            } catch {
                logError("\(context) decode \(T.self)", error)
            }
        }
        return results
    }

    private func fetchPayloads<T: Decodable>(
        sql: String,
        bind: [String] = [],
        as type: T.Type,
        on handle: OpaquePointer? = nil,
        using dec: JSONDecoder? = nil
    ) throws -> [T] {
        let target = handle ?? db
        let activeDecoder = dec ?? decoder
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(target, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(target)))
        }
        for (idx, value) in bind.enumerated() {
            sqlite3_bind_text(stmt, Int32(idx + 1), value, -1, sqliteTransient)
        }
        var results: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                throw LocalStoreError.sqlFailed(String(cString: sqlite3_errmsg(target)))
            }
            if let ptr = sqlite3_column_blob(stmt, 0) {
                let count = Int(sqlite3_column_bytes(stmt, 0))
                let data = Data(bytes: ptr, count: count)
                do {
                    results.append(try activeDecoder.decode(T.self, from: data))
                } catch {
                    Self.logError("fetchPayloads decode \(T.self)", error)
                }
            }
        }
        return results
    }
}
