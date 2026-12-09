import CryptoKit
import Foundation
import SQLite3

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
    /// The thread's id for a thread, or the message's id for a message.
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

/// Local-first SQLite WAL + FTS5 cache backing 0ms thread switching and <30ms Cmd-K search.
public final class LocalStore: @unchecked Sendable {
    private let writeLock = NSLock()
    private let readLock = NSLock()
    private let pendingLock = NSLock()
    private let writeQueue = DispatchQueue(label: "ai.anymorph.morphcode.localstore.writer", qos: .utility)
    private var db: OpaquePointer?
    private var readDb: OpaquePointer?
    private let hasDedicatedReadConnection: Bool
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let readDecoder = JSONDecoder()
    private let isoFormatter = ISO8601DateFormatter()

    private static func fingerprint(_ data: Data) -> SHA256.Digest {
        SHA256.hash(data: data)
    }

    // Coalescing slots for rapid @MainActor cache writes (latest-wins per slot).
    private var pendingCodeState: MorphCodeStateSnapshot?
    private var pendingLocalCodeState: MorphCodeStateSnapshot?
    private var pendingCodeMessages: [String: [CodeMessage]] = [:]
    private var pendingIndexCodeThreads: [String: CodeThread] = [:]
    private var pendingIndexCodeMessages: [String: (projectId: String, threadTitle: String, messages: [CodeMessage])] = [:]
    private var pendingForgetCodeThreads: Set<String> = []
    private var pendingCodeDrafts: [String: String] = [:]
    private var drainScheduled = false

    // Compact 32-byte SHA-256 fingerprints (guarded by `writeLock`) to skip no-op SQLite + FTS5 rewrites.
    private var lastCodeMetaFingerprints: [String: SHA256.Digest] = [:]
    private var lastCodeProjectsFingerprints: [String: SHA256.Digest] = [:]
    private var lastCodeThreadsFingerprints: [String: SHA256.Digest] = [:]
    private var lastCodeSchedulesFingerprints: [String: SHA256.Digest] = [:]
    private var lastCodeMessagesFingerprints: [String: SHA256.Digest] = [:]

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
        self.hasDedicatedReadConnection = !isInMemory

        try migrate()

        if !isInMemory {
            var openedRead: OpaquePointer?
            let readRC = sqlite3_open_v2(
                path,
                &openedRead,
                SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
                nil
            )
            if readRC == SQLITE_OK, let ro = openedRead {
                self.readDb = ro
                try exec("""
                PRAGMA busy_timeout = 5000;
                PRAGMA temp_store = MEMORY;
                PRAGMA cache_size = -4000;
                PRAGMA mmap_size = 33554432;
                PRAGMA query_only = ON;
                """, on: ro)
            } else {
                sqlite3_close(openedRead)
                self.readDb = nil
            }
        }
    }

    deinit {
        if let readDb {
            sqlite3_close(readDb)
        }
        if let db {
            sqlite3_close(db)
        }
    }

    private func withReadDB<T>(_ body: (OpaquePointer?, JSONDecoder) throws -> T) rethrows -> T {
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
        try exec("""
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA busy_timeout = 5000;
        PRAGMA temp_store = MEMORY;
        PRAGMA cache_size = -4000;
        PRAGMA mmap_size = 33554432;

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

        CREATE TABLE IF NOT EXISTS code_messages (
            thread_id TEXT PRIMARY KEY,
            updated_at TEXT NOT NULL,
            payload TEXT NOT NULL
        );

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
        """)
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

    // MARK: - Morph Code local cache (normalized tables + FTS5)

    private struct CodeWorkspaceMeta: Codable {
        let memberId: String
        let memberOsUser: String?
        let hostRuntime: String?
        let daemonVersion: String?
        let approvals: [CodeApproval]
        let artifacts: [CodeArtifact]
        let plugins: [CodePluginConnection]
        let accounts: [CodeAccountView]
        let availableModels: [CodeModelOption]?
        let hasSchedules: Bool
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

    private func cacheCodeWorkspace(_ snapshot: MorphCodeStateSnapshot, source: String) throws {
        let meta = CodeWorkspaceMeta(
            memberId: snapshot.memberId,
            memberOsUser: snapshot.memberOsUser,
            hostRuntime: snapshot.hostRuntime,
            daemonVersion: snapshot.daemonVersion,
            approvals: snapshot.approvals,
            artifacts: snapshot.artifacts,
            plugins: snapshot.plugins,
            accounts: snapshot.accounts,
            availableModels: snapshot.availableModels,
            hasSchedules: snapshot.schedules != nil
        )
        let localEncoder = JSONEncoder()
        let metaData = try localEncoder.encode(meta)
        let projectsData = try localEncoder.encode(snapshot.projects)
        let threadsData = try localEncoder.encode(snapshot.threads)
        let schedulesData = try localEncoder.encode(snapshot.schedules ?? [])
        let metaDigest = Self.fingerprint(metaData)
        let projectsDigest = Self.fingerprint(projectsData)
        let threadsDigest = Self.fingerprint(threadsData)
        let schedulesDigest = Self.fingerprint(schedulesData)

        writeLock.lock()
        defer { writeLock.unlock() }
        let metaChanged = lastCodeMetaFingerprints[source] != metaDigest
        let projectsChanged = lastCodeProjectsFingerprints[source] != projectsDigest
        let threadsChanged = lastCodeThreadsFingerprints[source] != threadsDigest
        let schedulesChanged = lastCodeSchedulesFingerprints[source] != schedulesDigest
        if !metaChanged && !projectsChanged && !threadsChanged && !schedulesChanged {
            return
        }

        let projectsById = threadsChanged || projectsChanged
            ? Dictionary(uniqueKeysWithValues: snapshot.projects.map { ($0.id, $0) })
            : [:]

        try exec("BEGIN IMMEDIATE TRANSACTION;")
        do {
            if metaChanged {
                try upsertMetaLocked(key: "morph_code_meta:\(source)", value: String(decoding: metaData, as: UTF8.self))
            }
            if projectsChanged {
                try runStatement("DELETE FROM code_projects WHERE source = ?;", bindings: [source])
                for project in snapshot.projects {
                    let json = String(decoding: try localEncoder.encode(project), as: UTF8.self)
                    try runStatement(
                        "INSERT OR REPLACE INTO code_projects (source, id, updated_at, payload) VALUES (?, ?, ?, ?);",
                        bindings: [source, project.id, project.updatedAt, json]
                    )
                }
            }
            if threadsChanged || projectsChanged {
                if threadsChanged {
                    try runStatement("DELETE FROM code_threads WHERE source = ?;", bindings: [source])
                }
                for thread in snapshot.threads {
                    if threadsChanged {
                        let json = String(decoding: try localEncoder.encode(thread), as: UTF8.self)
                        try runStatement(
                            "INSERT OR REPLACE INTO code_threads (source, id, project_id, updated_at, payload) VALUES (?, ?, ?, ?, ?);",
                            bindings: [source, thread.id, thread.projectId, thread.updatedAt, json]
                        )
                    }
                    let project = projectsById[thread.projectId]
                    let indexedBody = [
                        thread.title,
                        project?.name ?? "",
                        project?.workspacePath ?? "",
                        thread.branch ?? "",
                        thread.baseBranch ?? "",
                        thread.model,
                        L("Local Mac"),
                    ].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: " ")
                    try upsertCodeThreadSearchLocked(
                        threadId: thread.id,
                        projectId: thread.projectId,
                        title: thread.title,
                        body: indexedBody
                    )
                }
            }
            if schedulesChanged {
                try runStatement("DELETE FROM code_schedules WHERE source = ?;", bindings: [source])
                for schedule in snapshot.schedules ?? [] {
                    let json = String(decoding: try localEncoder.encode(schedule), as: UTF8.self)
                    try runStatement(
                        "INSERT OR REPLACE INTO code_schedules (source, id, updated_at, payload) VALUES (?, ?, ?, ?);",
                        bindings: [source, schedule.id, schedule.updatedAt, json]
                    )
                }
            }
            try exec("COMMIT;")
            lastCodeMetaFingerprints[source] = metaDigest
            lastCodeProjectsFingerprints[source] = projectsDigest
            lastCodeThreadsFingerprints[source] = threadsDigest
            lastCodeSchedulesFingerprints[source] = schedulesDigest
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    private func cachedCodeWorkspace(source: String, legacyMetaKey: String) throws -> MorphCodeStateSnapshot? {
        try withReadDB { handle, dec in
            if let metaJSON = try fetchMeta(key: "morph_code_meta:\(source)", on: handle),
               let metaData = metaJSON.data(using: .utf8) {
                let meta = try dec.decode(CodeWorkspaceMeta.self, from: metaData)
                let projects = try fetchPayloads(
                    sql: "SELECT payload FROM code_projects WHERE source = ? ORDER BY updated_at DESC;",
                    bind: [source],
                    as: CodeProject.self,
                    on: handle,
                    using: dec
                )
                let threads = try fetchPayloads(
                    sql: "SELECT payload FROM code_threads WHERE source = ? ORDER BY updated_at DESC;",
                    bind: [source],
                    as: CodeThread.self,
                    on: handle,
                    using: dec
                )
                let schedules: [CodeSchedule]? = meta.hasSchedules
                    ? try fetchPayloads(
                        sql: "SELECT payload FROM code_schedules WHERE source = ? ORDER BY updated_at DESC;",
                        bind: [source],
                        as: CodeSchedule.self,
                        on: handle,
                        using: dec
                    )
                    : nil
                return MorphCodeStateSnapshot(
                    memberId: meta.memberId,
                    memberOsUser: meta.memberOsUser,
                    hostRuntime: meta.hostRuntime,
                    daemonVersion: meta.daemonVersion,
                    projects: projects,
                    threads: threads,
                    approvals: meta.approvals,
                    artifacts: meta.artifacts,
                    plugins: meta.plugins,
                    accounts: meta.accounts,
                    availableModels: meta.availableModels,
                    schedules: schedules
                )
            }
            guard let json = try fetchMeta(key: legacyMetaKey, on: handle),
                  let data = json.data(using: .utf8) else {
                return nil
            }
            return try dec.decode(MorphCodeStateSnapshot.self, from: data)
        }
    }

    public func cacheCodeMessages(_ messages: [CodeMessage], threadId: String) throws {
        let encoded = try JSONEncoder().encode(messages)
        let digest = Self.fingerprint(encoded)
        writeLock.lock()
        defer { writeLock.unlock() }
        if lastCodeMessagesFingerprints[threadId] == digest {
            return
        }
        let json = String(decoding: encoded, as: UTF8.self)
        let updatedAt = messages.last?.createdAt ?? ""
        let fallbackTitle = String(messages.first(where: { $0.role == "user" })?.content.prefix(80) ?? "")

        try exec("BEGIN IMMEDIATE TRANSACTION;")
        do {
            try runStatement(
                "INSERT OR REPLACE INTO code_messages (thread_id, updated_at, payload) VALUES (?, ?, ?);",
                bindings: [threadId, updatedAt, json]
            )
            let threadMeta = fetchCachedCodeThreadMetaLocked(threadId: threadId)
            let projectId = threadMeta?.projectId ?? ""
            let threadTitle = threadMeta?.title ?? fallbackTitle
            for message in messages.suffix(40) {
                try runStatement(
                    "DELETE FROM code_search_index WHERE entity_id = ? AND kind = 'message';",
                    bindings: [message.id]
                )
                let body = Self.searchableText(of: message)
                guard !body.isEmpty else { continue }
                try runStatement(
                    "INSERT INTO code_search_index (entity_id, thread_id, project_id, kind, title, body) VALUES (?, ?, ?, 'message', ?, ?);",
                    bindings: [message.id, threadId, projectId, threadTitle, body]
                )
            }
            try exec("COMMIT;")
            lastCodeMessagesFingerprints[threadId] = digest
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    public func cachedCodeMessages(threadId: String) throws -> [CodeMessage] {
        try withReadDB { handle, dec in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            if sqlite3_prepare_v2(handle, "SELECT payload FROM code_messages WHERE thread_id = ?;", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, threadId, -1, sqliteTransient)
                if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_blob(stmt, 0) {
                    let count = Int(sqlite3_column_bytes(stmt, 0))
                    let data = Data(bytes: ptr, count: count)
                    return try dec.decode([CodeMessage].self, from: data)
                }
            }
            guard let json = try fetchMeta(key: "morph_code_msgs:\(threadId)", on: handle),
                  let data = json.data(using: .utf8) else {
                return []
            }
            return try dec.decode([CodeMessage].self, from: data)
        }
    }

    public func forgetCodeMessages(threadId: String) throws {
        pendingLock.lock()
        pendingCodeMessages.removeValue(forKey: threadId)
        pendingIndexCodeThreads.removeValue(forKey: threadId)
        pendingIndexCodeMessages.removeValue(forKey: threadId)
        pendingForgetCodeThreads.remove(threadId)
        pendingLock.unlock()

        writeLock.lock()
        defer { writeLock.unlock() }
        try exec("BEGIN IMMEDIATE TRANSACTION;")
        do {
            try runStatement("DELETE FROM code_messages WHERE thread_id = ?;", bindings: [threadId])
            try runStatement("DELETE FROM sync_meta WHERE key = ?;", bindings: ["morph_code_msgs:\(threadId)"])
            try runStatement("DELETE FROM code_search_index WHERE thread_id = ?;", bindings: [threadId])
            try runStatement("DELETE FROM code_drafts WHERE draft_key = ?;", bindings: [threadId])
            try exec("COMMIT;")
            lastCodeMessagesFingerprints.removeValue(forKey: threadId)
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    // MARK: - Per-thread composer drafts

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

    public func saveCodeDraftAsync(key: String, text: String) {
        pendingLock.lock()
        pendingCodeDrafts[key] = text
        scheduleDrainLocked()
        pendingLock.unlock()
    }

    public func cacheCodeStateAsync(_ snapshot: MorphCodeStateSnapshot) {
        pendingLock.lock()
        pendingCodeState = snapshot
        scheduleDrainLocked()
        pendingLock.unlock()
    }

    public func cacheMacCodeStateAsync(_ snapshot: MorphCodeStateSnapshot) {
        pendingLock.lock()
        pendingLocalCodeState = snapshot
        scheduleDrainLocked()
        pendingLock.unlock()
    }

    public func cacheCodeMessagesAsync(_ messages: [CodeMessage], threadId: String) {
        pendingLock.lock()
        pendingForgetCodeThreads.remove(threadId)
        pendingCodeMessages[threadId] = messages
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
        pendingLock.lock()
        pendingCodeMessages.removeValue(forKey: threadId)
        pendingIndexCodeThreads.removeValue(forKey: threadId)
        pendingIndexCodeMessages.removeValue(forKey: threadId)
        pendingCodeDrafts.removeValue(forKey: threadId)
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

    private func drainPendingWrites() {
        while true {
            pendingLock.lock()
            let codeState = pendingCodeState
            pendingCodeState = nil
            let localCode = pendingLocalCodeState
            pendingLocalCodeState = nil
            let messages = pendingCodeMessages
            pendingCodeMessages.removeAll(keepingCapacity: true)
            let indexThreads = Array(pendingIndexCodeThreads.values)
            pendingIndexCodeThreads.removeAll(keepingCapacity: true)
            let indexMessages = pendingIndexCodeMessages
            pendingIndexCodeMessages.removeAll(keepingCapacity: true)
            let forgets = pendingForgetCodeThreads
            pendingForgetCodeThreads.removeAll(keepingCapacity: true)
            let drafts = pendingCodeDrafts
            pendingCodeDrafts.removeAll(keepingCapacity: true)
            if codeState == nil && localCode == nil && messages.isEmpty
                && indexThreads.isEmpty && indexMessages.isEmpty && forgets.isEmpty && drafts.isEmpty {
                drainScheduled = false
                pendingLock.unlock()
                return
            }
            pendingLock.unlock()

            for threadId in forgets {
                try? forgetCodeMessages(threadId: threadId)
            }
            if let codeState {
                try? cacheCodeState(codeState)
            }
            if let localCode {
                try? cacheMacCodeState(localCode)
            }
            for (threadId, threadMessages) in messages {
                try? cacheCodeMessages(threadMessages, threadId: threadId)
            }
            if !indexThreads.isEmpty {
                try? indexCodeThreads(indexThreads)
            }
            for (threadId, entry) in indexMessages {
                try? indexCodeMessages(
                    threadId: threadId,
                    projectId: entry.projectId,
                    threadTitle: entry.threadTitle,
                    messages: entry.messages
                )
            }
            for (key, text) in drafts {
                try? saveCodeDraft(key: key, text: text)
            }
        }
    }

    public func flushAsyncWrites() {
        writeQueue.sync {
            drainPendingWrites()
        }
    }

    // MARK: - Morph Code FTS5 search

    public func indexCodeThreads(_ threads: [CodeThread]) throws {
        guard !threads.isEmpty else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        try inTransactionLocked {
            for thread in threads {
                let body = [thread.title, thread.branch, thread.baseBranch, thread.model]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                try upsertCodeThreadSearchLocked(
                    threadId: thread.id,
                    projectId: thread.projectId,
                    title: thread.title,
                    body: body
                )
            }
        }
    }

    public func indexCodeMessages(threadId: String, projectId: String, threadTitle: String, messages: [CodeMessage]) throws {
        guard !messages.isEmpty else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        try inTransactionLocked {
            for message in messages {
                try runStatement(
                    "DELETE FROM code_search_index WHERE entity_id = ? AND kind = 'message';",
                    bindings: [message.id]
                )
                let body = Self.searchableText(of: message)
                guard !body.isEmpty else { continue }
                try runStatement(
                    "INSERT INTO code_search_index (entity_id, thread_id, project_id, kind, title, body) VALUES (?, ?, ?, 'message', ?, ?);",
                    bindings: [message.id, threadId, projectId, threadTitle, body]
                )
            }
        }
    }

    public func removeCodeThreadFromSearch(threadId: String) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try runStatement("DELETE FROM code_search_index WHERE thread_id = ?;", bindings: [threadId])
    }

    public func searchCode(query: String, limit: Int = 30) throws -> [CodeSearchHit] {
        guard let ftsQuery = Self.ftsPrefixQuery(query, column: "body"), limit > 0 else { return [] }
        return try withReadDB { handle, _ in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = """
            SELECT entity_id, thread_id, project_id, kind, title, body,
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

    // MARK: - Private helpers

    private func upsertCodeThreadSearchLocked(threadId: String, projectId: String, title: String, body: String) throws {
        try runStatement(
            "DELETE FROM code_search_index WHERE entity_id = ? AND kind = 'thread';",
            bindings: [threadId]
        )
        try runStatement(
            "INSERT INTO code_search_index (entity_id, thread_id, project_id, kind, title, body) VALUES (?, ?, ?, 'thread', ?, ?);",
            bindings: [threadId, threadId, projectId, title, body]
        )
        try runStatement(
            "UPDATE code_search_index SET title = ?, project_id = ? WHERE thread_id = ? AND kind = 'message' AND title != ?;",
            bindings: [title, projectId, threadId, title]
        )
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

    private func inTransactionLocked(_ body: () throws -> Void) throws {
        try exec("SAVEPOINT code_search;")
        do {
            try body()
            try exec("RELEASE SAVEPOINT code_search;")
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
        if sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) {
            return String(cString: cStr)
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
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let ptr = sqlite3_column_blob(stmt, 0) {
                let count = Int(sqlite3_column_bytes(stmt, 0))
                let data = Data(bytes: ptr, count: count)
                results.append(try activeDecoder.decode(T.self, from: data))
            }
        }
        return results
    }
}
