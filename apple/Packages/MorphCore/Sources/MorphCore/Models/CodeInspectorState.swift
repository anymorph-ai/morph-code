import Foundation

/// Canonical scope keys for per-thread Morph Code right panel state.
public enum CodeInspectorScopeKey {
    public static let newThread = "new"

    public static func thread(_ threadId: String) -> String {
        "thread:\(threadId)"
    }

    public static func key(forThreadId threadId: String?) -> String {
        if let threadId, !threadId.isEmpty {
            return thread(threadId)
        }
        return newThread
    }

    public static func isPersistedKey(_ key: String) -> Bool {
        key.hasPrefix("thread:") && key.count > "thread:".count
    }
}

/// One thread's right panel: whether it shows, and its tabs. Hiding the panel keeps the tabs, as Codex's hidden tabs
/// layout does; closing the last tab hides the panel.
public struct CodeInspectorThreadState: Equatable, Codable, Sendable {
    public static let `default` = CodeInspectorThreadState()

    public var isPresented: Bool
    public var tabs: CodeInspectorTabList

    public init(isPresented: Bool = false, tabs: CodeInspectorTabList = CodeInspectorTabList()) {
        self.isPresented = isPresented
        self.tabs = tabs
    }

    /// Nothing to remember: hidden, with no tabs open or closed this session.
    public var isDefault: Bool {
        !isPresented && tabs.isEmpty && tabs.recentlyClosed.isEmpty
    }

    var isWorthPersisting: Bool {
        isPresented || !tabs.isEmpty
    }

    /// Version 2 opened a Changes tab (developer view) or a browser tab on its own whenever an empty panel opened.
    /// A hidden panel holding only that one tab comes back empty, as Codex and Antigravity never open a tab on their
    /// own; anything else the member opened stays.
    var droppingTabOpenedOnItsOwn: CodeInspectorThreadState {
        guard !isPresented, tabs.count == 1, let only = tabs.tabs.first, !only.isPinned,
              only.kind == .changes || (only.kind == .browser && (only.ordinal ?? 1) == 1) else { return self }
        return .default
    }
}

/// How the right panel sits beside the conversation: beside it, or over it in full view (Codex's split and full views).
public enum CodeInspectorLayout: String, Codable, Sendable {
    case split
    case full
}

/// The panel's layout with whether it shows, for Codex's layout keys: ⌘⇧B cycles split, full and hidden tabs, and ⌘⇧F
/// goes in and out of full view.
public struct CodeInspectorLayoutState: Equatable, Sendable {
    public var layout: CodeInspectorLayout
    public var isPresented: Bool

    public init(layout: CodeInspectorLayout, isPresented: Bool) {
        self.layout = layout
        self.isPresented = isPresented
    }

    /// Split → full → hidden tabs → split.
    public func cycled() -> Self {
        guard isPresented else { return Self(layout: .split, isPresented: true) }
        switch layout {
        case .split: return Self(layout: .full, isPresented: true)
        case .full: return Self(layout: .split, isPresented: false)
        }
    }

    /// Full view goes back to split; anything else opens the tabs in full view.
    public func togglingFullView() -> Self {
        if layout == .full {
            return Self(layout: .split, isPresented: true)
        }
        return Self(layout: .full, isPresented: true)
    }
}

/// Tracks each Morph Code thread's right panel (shown or hidden, and its tabs) independently, with bounded LRU
/// persistence for real threads.
public struct CodeInspectorThreadStore: Equatable, Sendable {
    public static let defaultMaxPersistedEntries = 200
    static let persistenceVersion = 3

    private struct Record: Equatable, Codable, Sendable {
        var state: CodeInspectorThreadState
        var sequence: UInt64
    }

    private struct PersistedPayload: Codable, Sendable {
        let version: Int
        let entries: [String: Record]
    }

    private var records: [String: Record] = [:]
    private var nextSequence: UInt64 = 1
    public let maxPersistedEntries: Int

    public init(maxPersistedEntries: Int = Self.defaultMaxPersistedEntries) {
        self.maxPersistedEntries = max(1, maxPersistedEntries)
    }

    // MARK: Reading

    public func state(forThreadId threadId: String?) -> CodeInspectorThreadState {
        state(forKey: CodeInspectorScopeKey.key(forThreadId: threadId))
    }

    public func state(forKey key: String) -> CodeInspectorThreadState {
        records[key]?.state ?? .default
    }

    public func isPresented(forThreadId threadId: String?) -> Bool {
        state(forThreadId: threadId).isPresented
    }

    /// The thread scope a tab belongs to, and the tab, wherever it is open.
    public func locate(tabId: String) -> (key: String, tab: CodeInspectorTab)? {
        for (key, record) in records {
            if let tab = record.state.tabs.tab(tabId) {
                return (key, tab)
            }
        }
        return nil
    }

    // MARK: Changing

    public mutating func setPresented(_ isPresented: Bool, forThreadId threadId: String?) {
        update(forThreadId: threadId) { $0.isPresented = isPresented }
    }

    @discardableResult
    public mutating func update<Result>(
        forThreadId threadId: String?,
        _ body: (inout CodeInspectorThreadState) -> Result
    ) -> Result {
        update(forKey: CodeInspectorScopeKey.key(forThreadId: threadId), body)
    }

    @discardableResult
    public mutating func update<Result>(
        forKey key: String,
        _ body: (inout CodeInspectorThreadState) -> Result
    ) -> Result {
        var current = records[key]?.state ?? .default
        let result = body(&current)
        store(current, forKey: key)
        return result
    }

    /// Moves the new-thread screen's panel onto the newly created thread and resets the new-thread slot.
    public mutating func migrateNewThread(to threadId: String) {
        guard !threadId.isEmpty else { return }
        let targetKey = CodeInspectorScopeKey.thread(threadId)
        if let newRecord = records.removeValue(forKey: CodeInspectorScopeKey.newThread),
           !newRecord.state.isDefault {
            store(newRecord.state, forKey: targetKey)
        }
    }

    /// Restores a failed draft thread's panel back onto the new-thread screen before deleting the thread.
    public mutating func restoreFailedDraftThread(from threadId: String) {
        guard !threadId.isEmpty else { return }
        let sourceKey = CodeInspectorScopeKey.thread(threadId)
        if let sourceRecord = records.removeValue(forKey: sourceKey),
           !sourceRecord.state.isDefault {
            store(sourceRecord.state, forKey: CodeInspectorScopeKey.newThread)
        }
    }

    public mutating func remove(forThreadId threadId: String?) {
        records.removeValue(forKey: CodeInspectorScopeKey.key(forThreadId: threadId))
    }

    public mutating func clearNewThread() {
        records.removeValue(forKey: CodeInspectorScopeKey.newThread)
    }

    public mutating func clearAll() {
        records.removeAll()
    }

    // MARK: Persistence

    public func encodedForPersistence() -> Data? {
        var sanitized: [String: Record] = [:]
        for (key, record) in records where CodeInspectorScopeKey.isPersistedKey(key) {
            var state = record.state
            state.tabs = state.tabs.sanitizedForPersistence()
            if state.tabs.isEmpty { state.isPresented = false }
            guard state.isWorthPersisting else { continue }
            sanitized[key] = Record(state: state, sequence: record.sequence)
        }
        if sanitized.count > maxPersistedEntries {
            let kept = sanitized.sorted { lhs, rhs in
                if lhs.value.sequence != rhs.value.sequence {
                    return lhs.value.sequence > rhs.value.sequence
                }
                return lhs.key < rhs.key
            }.prefix(maxPersistedEntries)
            sanitized = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        let payload = PersistedPayload(version: Self.persistenceVersion, entries: sanitized)
        return try? JSONEncoder().encode(payload)
    }

    public static func decodedFromPersistence(
        _ data: Data?,
        maxPersistedEntries: Int = Self.defaultMaxPersistedEntries
    ) -> CodeInspectorThreadStore {
        var store = CodeInspectorThreadStore(maxPersistedEntries: maxPersistedEntries)
        guard let data else { return store }
        var entries: [String: Record] = [:]
        if let payload = try? JSONDecoder().decode(PersistedPayload.self, from: data),
           payload.version == persistenceVersion {
            entries = payload.entries
        } else if let payload = try? JSONDecoder().decode(PersistedPayload.self, from: data), payload.version == 2 {
            for (key, record) in payload.entries {
                entries[key] = Record(state: record.state.droppingTabOpenedOnItsOwn, sequence: record.sequence)
            }
        } else if let legacy = try? JSONDecoder().decode(LegacyPayload.self, from: data), legacy.version == 1 {
            for (key, record) in legacy.entries {
                entries[key] = Record(state: record.state.migrated, sequence: record.sequence)
            }
        } else {
            return store
        }
        var maxSeq: UInt64 = 0
        for (key, record) in entries where CodeInspectorScopeKey.isPersistedKey(key) {
            var state = record.state
            if state.tabs.isEmpty { state.isPresented = false }
            guard state.isWorthPersisting else { continue }
            store.records[key] = Record(state: state, sequence: record.sequence)
            maxSeq = max(maxSeq, record.sequence)
        }
        store.nextSequence = maxSeq &+ 1
        if store.nextSequence == 0 {
            store.nextSequence = 1
        }
        return store
    }

    private mutating func store(_ state: CodeInspectorThreadState, forKey key: String) {
        if state.isDefault {
            records.removeValue(forKey: key)
            return
        }
        let seq = nextSequence
        nextSequence &+= 1
        if nextSequence == 0 { nextSequence = 1 }
        records[key] = Record(state: state, sequence: seq)
    }
}

// MARK: - Version 1 (one section per thread)

/// The panel before it had tabs: one of a fixed set of sections showed at a time.
private enum LegacyCodeInspectorSection: String, Codable {
    case file
    case changes
    case artifacts
    case terminal
    case preview
    case sideChat

    var tab: CodeInspectorTab {
        switch self {
        case .changes: return .changes()
        case .artifacts: return .files()
        case .terminal: return .terminal(ordinal: 1)
        case .sideChat: return .sideChat(nil)
        // File tabs were never kept, so a thread left on one comes back on the preview, as before.
        case .preview, .file: return .browser(url: nil, ordinal: 1)
        }
    }
}

private struct LegacyThreadState: Codable {
    let isPresented: Bool
    let section: LegacyCodeInspectorSection

    /// A panel that showed keeps the section it showed, as its tab. A hidden one remembered only the section it
    /// would open on, which the member never opened as a tab, so it starts with no tabs.
    var migrated: CodeInspectorThreadState {
        guard isPresented else { return .default }
        var tabs = CodeInspectorTabList()
        tabs.open(section.tab)
        return CodeInspectorThreadState(isPresented: true, tabs: tabs)
    }
}

private struct LegacyRecord: Codable {
    let state: LegacyThreadState
    let sequence: UInt64
}

private struct LegacyPayload: Codable {
    let version: Int
    let entries: [String: LegacyRecord]
}
