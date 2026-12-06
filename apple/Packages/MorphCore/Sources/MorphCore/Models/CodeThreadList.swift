import Foundation

/// Single-source-of-truth visual & triage priority for a Morph Code thread across sidebar rows,
/// folder headers, Dock/iOS badges, mode switchers, secondary windows, and keyboard triage (`⌥⌘↓`).
public enum CodeThreadVisualStatus: Int, Comparable, Sendable, Equatable, CaseIterable {
    /// Blocked on the member: approval card, interactive question, or cloud browser handoff (amber/orange).
    case awaitingAction = 0
    /// Turn ended in error and has not been read yet (red).
    case failed = 1
    /// Turn finished normally and has not been read yet (green).
    case completedUnread = 2
    /// Turn currently running (4-dot animation).
    case running = 3
    /// Calm read thread (no status dot).
    case idle = 4

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Whether this status demands the member's review or action.
    public var needsAttention: Bool {
        switch self {
        case .awaitingAction, .failed, .completedUnread:
            return true
        case .running, .idle:
            return false
        }
    }
}

/// What occupies the rightmost status/action slot of a Morph Code sidebar thread row.
/// Hovering a non-running thread swaps any status dot out for the quick-archive button in the
/// same trailing slot instead of placing the archive icon in front of the dot.
public enum CodeThreadTrailingAccessory: Equatable, Sendable {
    case quickArchive
    case statusDot(CodeThreadVisualStatus)
    case spinner
    case none

    public static func resolve(
        visualStatus: CodeThreadVisualStatus,
        isRunning: Bool,
        isHovered: Bool,
        allowsQuickArchive: Bool
    ) -> CodeThreadTrailingAccessory {
        if allowsQuickArchive && isHovered && !isRunning && visualStatus != .running {
            return .quickArchive
        }
        switch visualStatus {
        case .awaitingAction, .failed, .completedUnread:
            return .statusDot(visualStatus)
        case .running:
            return .spinner
        case .idle:
            return .none
        }
    }
}

/// Live client-side signals combined with a `CodeThread`'s persisted fields to classify its status.
public struct CodeThreadSignals: Sendable, Equatable {
    public let isRunning: Bool
    public let hasPendingApproval: Bool
    public let hasPendingQuestion: Bool
    public let hasBrowserHandoff: Bool

    public init(
        isRunning: Bool = false,
        hasPendingApproval: Bool = false,
        hasPendingQuestion: Bool = false,
        hasBrowserHandoff: Bool = false
    ) {
        self.isRunning = isRunning
        self.hasPendingApproval = hasPendingApproval
        self.hasPendingQuestion = hasPendingQuestion
        self.hasBrowserHandoff = hasBrowserHandoff
    }
}

/// A thread in a sidebar list, how many levels it sits under the thread it was delegated from, and whether it
/// opens the calm (read) section beneath active-status threads in its project.
public struct CodeThreadListEntry: Identifiable, Equatable, Sendable {
    public let thread: CodeThread
    public let depth: Int
    public let startsCalmGroup: Bool

    public init(thread: CodeThread, depth: Int, startsCalmGroup: Bool = false) {
        self.thread = thread
        self.depth = depth
        self.startsCalmGroup = startsCalmGroup
    }

    public var id: String { thread.id }
}

/// Aggregated update indicator for a project folder header.
public struct CodeProjectFolderSummary: Equatable, Sendable {
    public let highestAttention: CodeThreadVisualStatus?
    public let attentionCount: Int
    public let runningCount: Int

    public init(highestAttention: CodeThreadVisualStatus?, attentionCount: Int, runningCount: Int) {
        self.highestAttention = highestAttention
        self.attentionCount = attentionCount
        self.runningCount = runningCount
    }

    public static func summarize(
        _ threads: [CodeThread],
        signals: (CodeThread) -> CodeThreadSignals
    ) -> CodeProjectFolderSummary {
        var highest: CodeThreadVisualStatus?
        var attention = 0
        var running = 0
        for thread in threads {
            let status = thread.visualStatus(signals: signals(thread))
            if status.needsAttention {
                attention += 1
                if let current = highest {
                    if status < current { highest = status }
                } else {
                    highest = status
                }
            } else if status == .running {
                running += 1
            }
        }
        return CodeProjectFolderSummary(
            highestAttention: highest,
            attentionCount: attention,
            runningCount: running
        )
    }

    /// Status indicator drawn on the folder header: only collapsed folders surface a header
    /// indicator (highest-priority attention dot or running spinner); expanded folders omit it
    /// because child thread rows already display their own status directly below.
    public func headerStatus(isExpanded: Bool) -> CodeThreadVisualStatus? {
        guard !isExpanded else { return nil }
        if let highestAttention {
            return highestAttention
        }
        return runningCount > 0 ? .running : nil
    }

    /// Numeric count shown alongside a collapsed folder header indicator.
    public func headerCount(isExpanded: Bool) -> Int {
        guard !isExpanded else { return 0 }
        if attentionCount > 0 {
            return attentionCount
        }
        return runningCount
    }
}

extension CodeThread {
    /// Classifies the thread's visual & triage status from its fields and live runtime signals.
    public func visualStatus(signals: CodeThreadSignals = CodeThreadSignals()) -> CodeThreadVisualStatus {
        if signals.hasPendingApproval || status == "awaiting_approval" || signals.hasPendingQuestion || signals.hasBrowserHandoff {
            return .awaitingAction
        }
        if status == "error" && unreadCount > 0 {
            return .failed
        }
        if signals.isRunning || status == "running" {
            return .running
        }
        if unreadCount > 0 {
            return .completedUnread
        }
        return .idle
    }

    /// Orders threads by triage priority (`awaitingAction -> failed -> completedUnread -> running -> idle`,
    /// tie-breaking newest-first), nests delegated children beneath their parent, and flags the first calm
    /// top-level row when active-status threads sit above it.
    ///
    /// Pass `stickyThreadId` + `stickyStatus` when the member just clicked a completed/failed thread so its dot
    /// clears immediately while its row stays in place until focus moves to another thread.
    public static func nestedByTriage(
        _ threads: [CodeThread],
        signals: (CodeThread) -> CodeThreadSignals,
        stickyThreadId: String? = nil,
        stickyStatus: CodeThreadVisualStatus? = nil
    ) -> [CodeThreadListEntry] {
        guard !threads.isEmpty else { return [] }

        var sortStatusById: [String: CodeThreadVisualStatus] = [:]
        sortStatusById.reserveCapacity(threads.count)
        for thread in threads {
            let live = thread.visualStatus(signals: signals(thread))
            if thread.id == stickyThreadId, let stickyStatus, live == .idle {
                sortStatusById[thread.id] = stickyStatus
            } else {
                sortStatusById[thread.id] = live
            }
        }

        let sorted = threads.sorted { a, b in
            let ra = sortStatusById[a.id] ?? .idle
            let rb = sortStatusById[b.id] ?? .idle
            if ra != rb {
                return ra < rb
            }
            return newestFirst(a, b)
        }

        let nested = nestedByParent(sorted)

        // Determine each top-level family's highest status so we can place one subtle divider between
        // active-status families (attention / running) and calm (`idle`) families.
        var familyHasActiveStatus: [Int: Bool] = [:]
        var currentRootIndex = -1
        for (idx, entry) in nested.enumerated() {
            if entry.depth == 0 {
                currentRootIndex = idx
                familyHasActiveStatus[currentRootIndex] = (sortStatusById[entry.thread.id] ?? .idle) != .idle
            } else if currentRootIndex >= 0, (sortStatusById[entry.thread.id] ?? .idle) != .idle {
                familyHasActiveStatus[currentRootIndex] = true
            }
        }

        var sawActiveFamily = false
        var markedCalmStart = false
        return nested.enumerated().map { idx, entry in
            var startsCalm = false
            if entry.depth == 0 {
                let isActive = familyHasActiveStatus[idx] ?? false
                if isActive {
                    sawActiveFamily = true
                } else if sawActiveFamily && !markedCalmStart {
                    startsCalm = true
                    markedCalmStart = true
                }
            }
            return CodeThreadListEntry(thread: entry.thread, depth: entry.depth, startsCalmGroup: startsCalm)
        }
    }

    /// A thread list with each delegated thread right under the thread it was delegated from, one level deeper. The
    /// threads of one parent take the place of the first of them in `threads`, so newest-first lists keep recent work
    /// at the top; siblings keep their order. A delegated thread whose parent is not in `threads` stays a top-level row.
    public static func nestedByParent(_ threads: [CodeThread]) -> [CodeThreadListEntry] {
        let listed = Dictionary(threads.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var children: [String: [CodeThread]] = [:]
        for thread in threads {
            if let parentId = thread.parentThreadId, listed[parentId] != nil {
                children[parentId, default: []].append(thread)
            }
        }

        var entries: [CodeThreadListEntry] = []
        entries.reserveCapacity(threads.count)
        var placed = Set<String>()
        func place(_ thread: CodeThread, depth: Int) {
            guard placed.insert(thread.id).inserted else { return }
            entries.append(CodeThreadListEntry(thread: thread, depth: depth))
            for child in children[thread.id] ?? [] {
                place(child, depth: depth + 1)
            }
        }
        for thread in threads {
            place(topmostAncestor(of: thread, in: listed), depth: 0)
        }
        return entries
    }

    /// The ids a sidebar lists in its pinned section: the pinned threads and the threads delegated from them, however
    /// deep, so a pinned thread's delegated work stays under it.
    public static func pinnedSectionIds(in threads: [CodeThread]) -> Set<String> {
        let listed = Dictionary(threads.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var ids = Set<String>()
        for thread in threads {
            var current = thread
            var seen: Set<String> = [thread.id]
            while !current.isPinned, let parentId = current.parentThreadId, let parent = listed[parentId], seen.insert(parentId).inserted {
                current = parent
            }
            if current.isPinned {
                ids.insert(thread.id)
            }
        }
        return ids
    }

    /// The first thread up the delegation chain whose parent is not listed. A cycle in the chain ends at the last
    /// thread before it repeats.
    private static func topmostAncestor(of thread: CodeThread, in listed: [String: CodeThread]) -> CodeThread {
        var current = thread
        var seen: Set<String> = [thread.id]
        while let parentId = current.parentThreadId, let parent = listed[parentId], seen.insert(parentId).inserted {
            current = parent
        }
        return current
    }
}

extension CodeProject {
    /// Orders folder projects in the member's saved drag-and-drop sequence, keeping unseen projects in a stable
    /// creation order so folders never reshuffle when turns or scripts update timestamps.
    public static func ordered(_ projects: [CodeProject], savedIds: [String]) -> [CodeProject] {
        let byId = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [CodeProject] = []
        result.reserveCapacity(projects.count)
        var seen = Set<String>()
        for id in savedIds {
            if let project = byId[id], seen.insert(id).inserted {
                result.append(project)
            }
        }
        let remaining = projects
            .filter { seen.insert($0.id).inserted }
            .sorted { a, b in
                if a.createdAt != b.createdAt {
                    return a.createdAt < b.createdAt
                }
                if a.name != b.name {
                    return a.name.localizedStandardCompare(b.name) == .orderedAscending
                }
                return a.id < b.id
            }
        result.append(contentsOf: remaining)
        return result
    }

    /// Moves `sourceId` into the slot of `targetId`, returning the updated ordered project id list.
    public static func reorderedIds(current: [String], moving sourceId: String, to targetId: String) -> [String] {
        guard sourceId != targetId,
              let from = current.firstIndex(of: sourceId),
              let to = current.firstIndex(of: targetId) else {
            return current
        }
        var next = current
        let moved = next.remove(at: from)
        next.insert(moved, at: to)
        return next
    }
}
