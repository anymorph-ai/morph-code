import Foundation

/// Where a Morph Code thread's messages are fetched from.
public enum CodeThreadSyncSource: String, Sendable, Equatable {
    /// Cloud morphcode server over the network.
    case cloud
    /// Member's Mac bridge reached remotely through the server relay (iPhone / iPad).
    case macRelay
    /// This Mac's local morphcode bridge (`127.0.0.1`).
    case localBridge

    /// Resolves the sync source for a thread given whether it belongs to the Mac bridge and whether this device is macOS.
    public static func resolve(isLocalThread: Bool, isMacOS: Bool) -> CodeThreadSyncSource {
        if !isLocalThread {
            return .cloud
        }
        return isMacOS ? .localBridge : .macRelay
    }

    /// True when the thread is synced across a remote network connection.
    public var isRemote: Bool {
        self != .localBridge
    }

    /// SF Symbol representing the sync origin.
    public var originSymbolName: String {
        switch self {
        case .cloud: return "cloud"
        case .macRelay, .localBridge: return "laptopcomputer"
        }
    }

    /// Primary headline shown centered in an empty conversation canvas while syncing.
    public var emptySyncTitle: String {
        switch self {
        case .cloud: return L("Syncing cloud thread…")
        case .macRelay: return L("Syncing Mac thread…")
        case .localBridge: return L("Loading thread…")
        }
    }

    /// Secondary caption shown under the centered sync title.
    public var emptySyncSubtitle: String {
        switch self {
        case .cloud: return L("Fetching the latest messages from the remote server.")
        case .macRelay: return L("Fetching the latest messages from your connected Mac.")
        case .localBridge: return L("Loading thread history.")
        }
    }

    /// Compact label for the top floating sync pill while messages or a live turn are already visible.
    public var inlineSyncLabel: String {
        switch self {
        case .cloud: return L("Syncing cloud")
        case .macRelay: return L("Syncing Mac")
        case .localBridge: return L("Syncing")
        }
    }

    /// Error headline when an empty thread fails to sync.
    public var emptyErrorTitle: String {
        switch self {
        case .cloud: return L("Failed to load cloud thread.")
        case .macRelay: return L("Failed to load Mac thread.")
        case .localBridge: return L("Failed to load thread.")
        }
    }
}

/// Visual presentation for a Morph Code thread's message sync lifecycle.
///
/// Prevents blank canvases when opening uncached remote threads and provides a calm, T3 Code-style
/// sync indicator while refreshing cached threads or hydrating history behind a running turn.
public enum CodeThreadSyncPresentation: Equatable, Sendable {
    /// No sync chrome needed.
    case none
    /// Full centered sync indicator in an empty conversation viewport (shown immediately, 0ms delay).
    case emptySyncing(CodeThreadSyncSource)
    /// Compact top-floating sync pill over existing messages or an active live turn.
    /// When `immediate` is false, the view applies a brief grace delay so sub-200ms local refreshes never flicker.
    case inlineSyncing(CodeThreadSyncSource, immediate: Bool)
    /// Compact retryable sync failure banner while an active live turn is shown with no loaded messages yet.
    case inlineError(source: CodeThreadSyncSource, message: String)
    /// Centered sync failure state with retry action when no cached messages exist.
    case emptyError(source: CodeThreadSyncSource, message: String)

    /// Resolves the sync presentation for the active thread.
    ///
    /// - Parameters:
    ///   - hasMessages: Whether at least one stored message is currently shown for the thread.
    ///   - hasActiveRun: Whether an active live turn is currently rendered for the thread.
    ///   - isLoading: Whether a `loadCodeMessages` fetch is currently in flight for the thread.
    ///   - hasSyncedOnce: Whether the thread has completed at least one server fetch (or was created locally) in this session.
    ///   - loadError: Non-nil error message if the most recent fetch failed while empty.
    ///   - source: Where this thread's messages are synced from.
    public static func resolve(
        hasMessages: Bool,
        hasActiveRun: Bool,
        isLoading: Bool,
        hasSyncedOnce: Bool,
        loadError: String?,
        source: CodeThreadSyncSource
    ) -> CodeThreadSyncPresentation {
        if !hasMessages && !hasActiveRun {
            if isLoading || (!hasSyncedOnce && loadError == nil) {
                return .emptySyncing(source)
            }
            if let loadError {
                return .emptyError(source: source, message: loadError)
            }
            return .none
        }

        if isLoading {
            return .inlineSyncing(source, immediate: !hasMessages)
        }
        if !hasMessages && hasActiveRun {
            if let loadError, !loadError.isEmpty {
                return .inlineError(source: source, message: loadError)
            }
            if !hasSyncedOnce {
                return .inlineSyncing(source, immediate: true)
            }
        }
        return .none
    }

    /// Decides whether an incoming workspace snapshot should trigger a background message fetch for the
    /// currently open thread. Prevents infinite reload loops on genuinely empty threads whose `messages`
    /// array stays empty after syncing, and avoids piling up duplicate fetches while one is already in flight.
    public static func shouldReloadOnSnapshot(
        updatedAtChanged: Bool,
        hasMessages: Bool,
        hasSyncedOnce: Bool,
        hasLoadError: Bool,
        isLoading: Bool,
        hasActiveRun: Bool = false,
        messageRevisionChanged: Bool = false,
        needsRunPromptSync: Bool = false
    ) -> Bool {
        if messageRevisionChanged { return true }
        guard !isLoading else { return false }
        if hasActiveRun {
            if needsRunPromptSync {
                return true
            }
            // While a turn streams live, avoid churning history on every timestamp tick once messages are visible,
            // but always hydrate missing history or retry after a prior fetch error.
            return !hasMessages && (!hasSyncedOnce || hasLoadError || updatedAtChanged)
        }
        if updatedAtChanged || hasLoadError {
            return true
        }
        return !hasSyncedOnce && !hasMessages
    }

    /// Decides whether opening a thread (or auth/bridge coming online while viewing it) should trigger a fetch.
    public static func shouldFetchOnOpen(
        hasMessages: Bool,
        hasSyncedOnce: Bool,
        hasLoadError: Bool,
        isLoading: Bool,
        supersedeInFlight: Bool = false
    ) -> Bool {
        guard !isLoading || supersedeInFlight else { return false }
        return !hasMessages || !hasSyncedOnce || hasLoadError
    }
}

/// Visual state for an empty Morph Chat conversation pane so failed uncached room loads show a retryable error
/// instead of staying stuck on "대화를 불러오는 중입니다." forever.
public enum ChatRoomEmptyPresentation: Equatable, Sendable {
    case loading
    case error(String)
    case emptySearch
    case emptyRoom

    public static func resolve(
        hasDetail: Bool,
        isLoading: Bool,
        loadError: String?,
        hasSearchQuery: Bool
    ) -> ChatRoomEmptyPresentation {
        if !hasDetail {
            if isLoading {
                return .loading
            }
            if let loadError, !loadError.isEmpty {
                return .error(loadError)
            }
            return .loading
        }
        return hasSearchQuery ? .emptySearch : .emptyRoom
    }

    /// Decides whether opening a chat room (or auth becoming ready) should trigger a fetch.
    public static func shouldFetchOnOpen(
        hasDetail: Bool,
        hasLoadError: Bool,
        isLoading: Bool,
        supersedeInFlight: Bool = false
    ) -> Bool {
        guard !isLoading || supersedeInFlight else { return false }
        return !hasDetail || hasLoadError
    }
}

/// Per-directory loading state for the Inspector file tree so failed root or subdirectory loads stop spinning
/// and surface an explicit retry action.
public enum CodeWorkspaceTreeNodeState: Equatable, Sendable {
    case loaded
    case loading
    case failed(String?)

    public static func resolve(
        hasEntries: Bool,
        isLoading: Bool,
        loadError: String?
    ) -> CodeWorkspaceTreeNodeState {
        if hasEntries {
            return .loaded
        }
        if isLoading {
            return .loading
        }
        return .failed(loadError)
    }
}

/// Pure pagination merge logic for Morph Code thread messages so refreshing the latest page never
/// discards older pages the member already loaded, while still honoring full-history refreshes,
/// edits/rewinds, and disjoint gap resets.
public enum CodeMessagePagination {
    public struct MergeResult: Equatable, Sendable {
        public let messages: [CodeMessage]
        public let hasMore: Bool
        public let totalCount: Int

        public init(messages: [CodeMessage], hasMore: Bool, totalCount: Int) {
            self.messages = messages
            self.hasMore = hasMore
            self.totalCount = totalCount
        }
    }

    public static func mergeLatestPage(
        existing: [CodeMessage],
        existingHasMore: Bool?,
        latest: [CodeMessage],
        latestHasMore: Bool,
        latestTotalCount: Int?,
        messageRevisionChanged: Bool = false
    ) -> MergeResult {
        guard !latest.isEmpty else {
            return MergeResult(messages: [], hasMore: false, totalCount: 0)
        }
        // When the server returned the complete history (`latestHasMore == false`), take it verbatim so
        // messages removed by edit/rewind are never resurrected from the prior local copy.
        // In-place edits may also have affected rows outside the latest page. Fetch those again on demand.
        guard !messageRevisionChanged, latestHasMore, !existing.isEmpty, let boundaryId = latest.first?.id,
              let overlapIndex = existing.firstIndex(where: { $0.id == boundaryId }) else {
            return MergeResult(
                messages: latest,
                hasMore: latestHasMore,
                totalCount: latestTotalCount ?? latest.count
            )
        }

        let latestIds = Set(latest.map(\.id))
        let olderPrefix = existing[..<overlapIndex].filter { !latestIds.contains($0.id) }
        guard !olderPrefix.isEmpty else {
            return MergeResult(
                messages: latest,
                hasMore: latestHasMore,
                totalCount: latestTotalCount ?? latest.count
            )
        }

        let merged = olderPrefix + latest
        let resolvedTotal = max(latestTotalCount ?? merged.count, merged.count)
        let resolvedHasMore: Bool
        if let latestTotalCount {
            resolvedHasMore = merged.count < latestTotalCount
        } else {
            resolvedHasMore = existingHasMore ?? latestHasMore
        }
        return MergeResult(messages: merged, hasMore: resolvedHasMore, totalCount: resolvedTotal)
    }

    /// Allows `?after=<lastId>` delta fetches only once a full-page load in this session established
    /// `knownOmittedOlderCount` and the thread's `messageRevision` matches the last synced copy.
    public static func shouldAllowDeltaFetch(
        force: Bool,
        existingCount: Int,
        knownOmittedOlderCount: Int?,
        threadMessageRevision: UInt64?,
        syncedMessageRevision: UInt64?
    ) -> Bool {
        guard !force, existingCount > 0, knownOmittedOlderCount != nil else {
            return false
        }
        if let rev = threadMessageRevision, rev > 0 {
            return syncedMessageRevision == rev
        }
        return true
    }

    /// Verifies that a merged delta tail still accounts for every message on the server (`omittedOlderCount + mergedCount == serverTotalCount`).
    /// A mismatch indicates a gap before the `after` cursor (e.g. a skipped user message) and triggers a full latest-page reload.
    public static func isDeltaResultConsistent(
        mergedCount: Int,
        omittedOlderCount: Int?,
        serverTotalCount: Int?
    ) -> Bool {
        guard let serverTotalCount else { return true }
        guard let omittedOlderCount else { return false }
        return omittedOlderCount + mergedCount == serverTotalCount
    }
}

/// Decision for applying messages carried on a thread SSE event (`user_message`, `snapshot`, `done`, `error`, `compacted`).
public enum CodeStreamAppendPlan: Equatable, Sendable {
    case append([CodeMessage], expectedTotalCount: Int?)
    case alreadyPresent
    case needsReload
}

/// Guards thread message history and SQLite cache against gaps when SSE stream events arrive from turns
/// initiated on another device, after sleep, on cold threads, or from legacy daemons without chain metadata.
public enum CodeStreamMessageSyncPolicy {
    public static func planStreamAppend(
        existing: [CodeMessage]?,
        hasSyncedOnce: Bool,
        eventUserMessage: CodeMessage?,
        eventReplyMessage: CodeMessage?,
        prevMessageId: String?,
        serverMessageCount: Int?,
        omittedOlderCount: Int?,
        runSubmittedMessageId: String?,
        isReplyEvent: Bool
    ) -> CodeStreamAppendPlan {
        let trimmedPrev = prevMessageId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let prevId = (trimmedPrev?.isEmpty == false) ? trimmedPrev : nil
        let hasChainMetadata = (serverMessageCount != nil) || (prevId != nil)

        if eventUserMessage == nil && eventReplyMessage == nil {
            return isReplyEvent ? .needsReload : .alreadyPresent
        }

        guard let msgs = existing else {
            var candidate: [CodeMessage] = []
            if let userMsg = eventUserMessage { candidate.append(userMsg) }
            if let replyMsg = eventReplyMessage { candidate.append(replyMsg) }
            if hasChainMetadata, prevId == nil, let total = serverMessageCount, total == candidate.count {
                return .append(candidate, expectedTotalCount: total)
            }
            return .needsReload
        }

        func matchesServerCount(adding newCount: Int) -> Bool {
            guard let serverMessageCount else { return true }
            let nextCount = msgs.count + newCount
            if let omittedOlderCount {
                return omittedOlderCount + nextCount == serverMessageCount
            }
            return nextCount == serverMessageCount
        }

        let lastId = msgs.last?.id
        let lastRole = msgs.last?.role

        if hasChainMetadata {
            if let userMsg = eventUserMessage, let replyMsg = eventReplyMessage {
                if msgs.contains(where: { $0.id == replyMsg.id }) {
                    return msgs.contains(where: { $0.id == userMsg.id }) ? .alreadyPresent : .needsReload
                }
                if lastId == userMsg.id {
                    return matchesServerCount(adding: 1)
                        ? .append([replyMsg], expectedTotalCount: serverMessageCount)
                        : .needsReload
                }
                if msgs.contains(where: { $0.id == userMsg.id }) {
                    return .needsReload
                }
                if lastId == prevId {
                    return matchesServerCount(adding: 2)
                        ? .append([userMsg, replyMsg], expectedTotalCount: serverMessageCount)
                        : .needsReload
                }
                return .needsReload
            }

            if let single = eventUserMessage ?? eventReplyMessage {
                if msgs.contains(where: { $0.id == single.id }) {
                    return .alreadyPresent
                }
                if lastId == prevId {
                    return matchesServerCount(adding: 1)
                        ? .append([single], expectedTotalCount: serverMessageCount)
                        : .needsReload
                }
                return .needsReload
            }
            return .alreadyPresent
        }

        if let replyMsg = eventReplyMessage {
            if msgs.contains(where: { $0.id == replyMsg.id }) {
                return .alreadyPresent
            }
            if isReplyEvent {
                let hasTurnUserAtTail: Bool = {
                    if let submittedId = runSubmittedMessageId, !submittedId.isEmpty {
                        return lastId == submittedId || (lastRole == "user" && msgs.contains(where: { $0.id == submittedId }))
                    }
                    return lastRole == "user"
                }()
                return hasTurnUserAtTail
                    ? .append([replyMsg], expectedTotalCount: nil)
                    : .needsReload
            }
            return (hasSyncedOnce && !msgs.isEmpty)
                ? .append([replyMsg], expectedTotalCount: nil)
                : .needsReload
        }

        if let userMsg = eventUserMessage {
            if msgs.contains(where: { $0.id == userMsg.id }) {
                return .alreadyPresent
            }
            return (hasSyncedOnce && !msgs.isEmpty)
                ? .append([userMsg], expectedTotalCount: nil)
                : .needsReload
        }

        return .alreadyPresent
    }
}

/// Non-starving trailing coalescer for workspace change streams (`/v1/code/events`).
///
/// Coalesces brief event bursts over `quietDelay` while bounding total deferral at `maxWait`,
/// so sustained high-frequency activity (e.g. multiple active turns emitting token usage every ~100ms)
/// never starves workspace refreshes and never cancels an in-flight reload.
public struct CodeWorkspaceEventCoalescer: Sendable, Equatable {
    public let quietDelay: TimeInterval
    public let maxWait: TimeInterval
    public private(set) var isRunning: Bool = false
    public private(set) var hasPending: Bool = false
    private var firstPendingAt: TimeInterval?
    private var lastPendingAt: TimeInterval?

    public init(quietDelay: TimeInterval, maxWait: TimeInterval) {
        self.quietDelay = max(0, quietDelay)
        self.maxWait = max(self.quietDelay, maxWait)
    }

    /// Records a workspace change at `now` and returns the sleep interval until the next flush,
    /// or `nil` when a reload is already running (in which case a trailing pass will run on `finishRun`).
    public mutating func markChanged(at now: TimeInterval) -> TimeInterval? {
        hasPending = true
        if firstPendingAt == nil {
            firstPendingAt = now
        }
        lastPendingAt = now
        return nextDelay(at: now)
    }

    /// Remaining seconds before the coalescer should flush at `now`, or `nil` if idle or running.
    public func nextDelay(at now: TimeInterval) -> TimeInterval? {
        guard hasPending, !isRunning else { return nil }
        let quietTarget = (lastPendingAt ?? now) + quietDelay
        let maxTarget = (firstPendingAt ?? now) + maxWait
        return max(0, min(quietTarget, maxTarget) - now)
    }

    /// Transitions into the running state when ready at `now`, clearing pending timestamps for this pass.
    public mutating func beginRunIfReady(at now: TimeInterval) -> Bool {
        guard let delay = nextDelay(at: now), delay <= 0.0005 else {
            return false
        }
        isRunning = true
        hasPending = false
        firstPendingAt = nil
        lastPendingAt = nil
        return true
    }

    /// Marks the active reload finished and returns the remaining delay if another change arrived in flight.
    public mutating func finishRun(at now: TimeInterval) -> TimeInterval? {
        isRunning = false
        return nextDelay(at: now)
    }

    /// Clears all pending/running state (used on reset/disconnect).
    public mutating func reset() {
        isRunning = false
        hasPending = false
        firstPendingAt = nil
        lastPendingAt = nil
    }
}

/// Guards per-thread SSE updates against resurrecting archived threads from late pre-archive payloads.
public enum CodeThreadStreamMergePolicy {
    public struct Result: Equatable, Sendable {
        public let thread: CodeThread
        public let preservedArchiveState: Bool

        public init(thread: CodeThread, preservedArchiveState: Bool) {
            self.thread = thread
            self.preservedArchiveState = preservedArchiveState
        }
    }

    public static func mergeStreamThread(
        incoming: CodeThread,
        existing: CodeThread?,
        eventType: String
    ) -> Result {
        guard let existing, existing.isEffectivelyArchived, !incoming.isEffectivelyArchived else {
            return Result(thread: incoming, preservedArchiveState: false)
        }
        if eventType == "ready",
           incoming.status == "running",
           incoming.updatedAt > existing.updatedAt {
            return Result(thread: incoming, preservedArchiveState: false)
        }
        var preserved = incoming
        preserved.archivedAt = existing.archivedAt
        preserved.settledAt = existing.settledAt
        return Result(thread: preserved, preservedArchiveState: true)
    }
}

/// Resolves the stable SQLite/RAM cache key for the active Mac workspace so cold launch and runtime writes
/// always read and update the same slot.
public enum CodeMacWorkspaceCacheKey {
    public static let localMacKey = "local-mac"

    public static func resolve(
        isMacOS: Bool,
        isUsingRemoteMac: Bool,
        selectedMacDeviceId: String?,
        remoteDeviceId: String?,
        selectedMacId: String?
    ) -> String? {
        if isMacOS && !isUsingRemoteMac {
            return localMacKey
        }
        for candidate in [selectedMacDeviceId, remoteDeviceId, selectedMacId] {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
               !trimmed.isEmpty,
               UUID(uuidString: trimmed) == nil {
                return trimmed
            }
        }
        return nil
    }
}

/// Decides when a locally recorded deleted-thread tombstone should be cleared against an incoming workspace snapshot.
/// Prevents spurious tombstones (for example from a transient relay error or delete race) from hiding live server
/// threads forever while keeping genuine in-flight or just-completed deletes hidden across stale pushes.
public enum CodeDeletedThreadTombstonePolicy {
    public struct Decision: Equatable, Sendable {
        public let shouldRemoveTombstone: Bool
        public let needsVerificationRefresh: Bool

        public init(shouldRemoveTombstone: Bool, needsVerificationRefresh: Bool = false) {
            self.shouldRemoveTombstone = shouldRemoveTombstone
            self.needsVerificationRefresh = needsVerificationRefresh
        }
    }

    public static func evaluate(
        isInFlight: Bool,
        isAbsentFromSnapshot: Bool,
        isAuthoritativeAfterDelete: Bool,
        isPushSnapshot: Bool,
        elapsedSinceCompleted: TimeInterval,
        absentPushGraceSeconds: TimeInterval = 2.0,
        presentPushExpirySeconds: TimeInterval = 5.0
    ) -> Decision {
        guard !isInFlight else {
            return Decision(shouldRemoveTombstone: false)
        }
        if isAuthoritativeAfterDelete {
            return Decision(shouldRemoveTombstone: true)
        }
        if isPushSnapshot {
            if isAbsentFromSnapshot && elapsedSinceCompleted >= absentPushGraceSeconds {
                return Decision(shouldRemoveTombstone: true)
            }
            if !isAbsentFromSnapshot && elapsedSinceCompleted >= presentPushExpirySeconds {
                return Decision(shouldRemoveTombstone: true, needsVerificationRefresh: true)
            }
        }
        return Decision(shouldRemoveTombstone: false)
    }
}
