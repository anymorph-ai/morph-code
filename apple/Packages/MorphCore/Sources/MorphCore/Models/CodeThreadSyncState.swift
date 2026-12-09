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
        case .localBridge: return L("Loading conversation…")
        }
    }

    /// Secondary caption shown under the centered sync title.
    public var emptySyncSubtitle: String {
        switch self {
        case .cloud: return L("Fetching the latest messages from the remote server.")
        case .macRelay: return L("Fetching the latest messages from your connected Mac.")
        case .localBridge: return L("Loading conversation history.")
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
        case .cloud: return L("Failed to load cloud conversation.")
        case .macRelay: return L("Failed to load Mac conversation.")
        case .localBridge: return L("Failed to load conversation.")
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
        if !hasMessages && hasActiveRun && !hasSyncedOnce && loadError == nil {
            return .inlineSyncing(source, immediate: true)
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
        isLoading: Bool
    ) -> Bool {
        guard !isLoading else { return false }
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
        isLoading: Bool
    ) -> Bool {
        guard !isLoading else { return false }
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
        latestTotalCount: Int?
    ) -> MergeResult {
        guard !latest.isEmpty else {
            return MergeResult(messages: [], hasMore: false, totalCount: 0)
        }
        // When the server returned the complete history (`latestHasMore == false`), take it verbatim so
        // messages removed by edit/rewind are never resurrected from the prior local copy.
        guard latestHasMore, !existing.isEmpty, let boundaryId = latest.first?.id,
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
}
