import Foundation

/// A single ranked thread hit returned by `CodeCatalogIndex.search(query:includeArchived:limit:)`.
public struct CodeCatalogSearchMatch: Equatable, Sendable, Identifiable {
    public var id: String { thread.id }
    public let thread: CodeThread
    public let projectName: String
    public let score: Int
    public let snippet: String

    public init(thread: CodeThread, projectName: String, score: Int, snippet: String) {
        self.thread = thread
        self.projectName = projectName
        self.score = score
        self.snippet = snippet
    }
}

/// Pre-indexed, immutable snapshot of Morph Code threads, projects, schedules, and thread groups
/// enabling O(1) lookups, precomputed Working / Thread Groups / Projects navigation order, attention metrics,
/// and sub-millisecond multi-term UTF-8 `memmem` search.
public struct CodeCatalogIndex: Sendable, Equatable {
    private struct IndexedThread: Sendable {
        let thread: CodeThread
        let projectName: String
        let isArchived: Bool
        let orderRank: Int
        let lowerTitle: String
        let lowerProjectName: String
        let lowerRepoName: String
        let lowerBranch: String
        let lowerModel: String
        let lowerMeta: String
        let defaultSnippet: String
    }

    public static let empty = CodeCatalogIndex(threads: [], projects: [])

    public let threads: [CodeThread]
    public let projects: [CodeProject]
    public let schedules: [CodeSchedule]
    public let threadGroups: [CodeThreadGroup]
    public let activeScheduleIds: Set<String>
    public let listedThreads: [CodeThread]
    public let archivedThreads: [CodeThread]
    public let snoozedThreads: [CodeThread]
    public let workingThreads: [CodeThread]
    public let pinnedThreadIds: Set<String>
    public let orderedNavigationIds: [String]
    public let pendingApprovalCount: Int
    public let attentionCount: Int
    public let highestAttentionStatus: CodeThreadVisualStatus?

    private let threadsById: [String: CodeThread]
    private let projectsById: [String: CodeProject]
    private let schedulesById: [String: CodeSchedule]
    private let signalsByThreadId: [String: CodeThreadSignals]
    private let visualStatusByThreadId: [String: CodeThreadVisualStatus]
    private let groupIdByThreadId: [String: String]
    private let orderedIndexByThreadId: [String: Int]
    private let listedEntries: [IndexedThread]
    private let archivedEntries: [IndexedThread]

    public static func == (lhs: CodeCatalogIndex, rhs: CodeCatalogIndex) -> Bool {
        guard lhs.pendingApprovalCount == rhs.pendingApprovalCount,
              lhs.attentionCount == rhs.attentionCount,
              lhs.highestAttentionStatus == rhs.highestAttentionStatus,
              lhs.threads.count == rhs.threads.count,
              lhs.projects.count == rhs.projects.count,
              lhs.schedules.count == rhs.schedules.count,
              lhs.threadGroups.count == rhs.threadGroups.count,
              lhs.orderedNavigationIds.count == rhs.orderedNavigationIds.count,
              lhs.workingThreads.count == rhs.workingThreads.count,
              lhs.snoozedThreads.count == rhs.snoozedThreads.count,
              lhs.archivedThreads.count == rhs.archivedThreads.count,
              lhs.listedThreads.count == rhs.listedThreads.count else {
            return false
        }
        return lhs.orderedNavigationIds == rhs.orderedNavigationIds
            && lhs.activeScheduleIds == rhs.activeScheduleIds
            && lhs.pinnedThreadIds == rhs.pinnedThreadIds
            && lhs.signalsByThreadId == rhs.signalsByThreadId
            && lhs.visualStatusByThreadId == rhs.visualStatusByThreadId
            && lhs.threads == rhs.threads
            && lhs.projects == rhs.projects
            && lhs.schedules == rhs.schedules
            && lhs.threadGroups == rhs.threadGroups
            && lhs.workingThreads == rhs.workingThreads
            && lhs.snoozedThreads == rhs.snoozedThreads
    }

    public init(
        threads: [CodeThread],
        projects: [CodeProject],
        schedules: [CodeSchedule] = [],
        threadGroups: [CodeThreadGroup] = [],
        approvalsByThread: [String: Int] = [:],
        questionsByThread: [String: Int] = [:],
        liveRunThreadIds: Set<String> = [],
        activeBrowserHandoffThreadIds: Set<String> = [],
        listedUnder: [String: String]? = nil,
        stickyThreadId: String? = nil,
        stickyStatus: CodeThreadVisualStatus? = nil,
        now: Date = Date(),
        alreadySorted: Bool = false
    ) {
        let sortedThreads = alreadySorted ? threads : threads.sorted(by: CodeThread.newestFirst)
        let sortedGroups = threadGroups.sorted { lhs, rhs in
            if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id < rhs.id
        }

        self.threads = sortedThreads
        self.projects = projects
        self.schedules = schedules
        self.threadGroups = sortedGroups

        var projectsById: [String: CodeProject] = [:]
        projectsById.reserveCapacity(projects.count)
        var lowerProjectNameById: [String: String] = [:]
        lowerProjectNameById.reserveCapacity(projects.count)
        var lowerRepoNameById: [String: String] = [:]
        lowerRepoNameById.reserveCapacity(projects.count)
        var hiddenProjectIds = Set<String>()
        for project in projects {
            if projectsById[project.id] == nil {
                projectsById[project.id] = project
                lowerProjectNameById[project.id] = project.name.lowercased()
                lowerRepoNameById[project.id] = Self.repoSearchText(for: project).lowercased()
            }
            if project.isConversations {
                hiddenProjectIds.insert(project.id)
            }
        }

        var schedulesById: [String: CodeSchedule] = [:]
        schedulesById.reserveCapacity(schedules.count)
        var activeScheduleIds = Set<String>()
        for schedule in schedules {
            if schedulesById[schedule.id] == nil {
                schedulesById[schedule.id] = schedule
            }
            if schedule.enabled, let next = schedule.nextRunAt, !next.isEmpty {
                activeScheduleIds.insert(schedule.id)
            }
        }

        var threadsById: [String: CodeThread] = [:]
        threadsById.reserveCapacity(sortedThreads.count)
        var signalsByThreadId: [String: CodeThreadSignals] = [:]
        signalsByThreadId.reserveCapacity(sortedThreads.count)
        var visualStatusByThreadId: [String: CodeThreadVisualStatus] = [:]
        visualStatusByThreadId.reserveCapacity(sortedThreads.count)

        var listed: [CodeThread] = []
        listed.reserveCapacity(sortedThreads.count)
        var activeListed: [CodeThread] = []
        activeListed.reserveCapacity(sortedThreads.count)
        var activeListedIds = Set<String>()
        activeListedIds.reserveCapacity(sortedThreads.count)
        var archived: [CodeThread] = []
        var snoozed: [CodeThread] = []
        var working: [CodeThread] = []

        var pendingApprovalsTotal = 0
        var attentionTotal = 0
        var bestAttention: CodeThreadVisualStatus?

        for thread in sortedThreads {
            if threadsById[thread.id] == nil {
                threadsById[thread.id] = thread
            }

            let approvalCount = approvalsByThread[thread.id] ?? 0
            let questionCount = questionsByThread[thread.id] ?? 0
            let isLive = liveRunThreadIds.contains(thread.id)
            let hasHandoff = activeBrowserHandoffThreadIds.contains(thread.id)

            let signals = CodeThreadSignals(
                isRunning: isLive,
                hasPendingApproval: approvalCount > 0,
                hasPendingQuestion: questionCount > 0,
                hasBrowserHandoff: hasHandoff
            )
            let visualStatus = thread.visualStatus(signals: signals)
            signalsByThreadId[thread.id] = signals
            visualStatusByThreadId[thread.id] = visualStatus

            guard !thread.isHiddenChild, !hiddenProjectIds.contains(thread.projectId) else {
                continue
            }

            if thread.isEffectivelyArchived {
                archived.append(thread)
                continue
            }

            listed.append(thread)
            if approvalCount > 0 {
                pendingApprovalsTotal += approvalCount
            }

            let isSnoozed = thread.isSnoozed(now: now, activeScheduleIds: activeScheduleIds)
            if isSnoozed {
                snoozed.append(thread)
            } else {
                activeListed.append(thread)
                activeListedIds.insert(thread.id)

                let rawStatus = thread.status
                let isAwaitingApproval: Bool
                let hasErrorStatus: Bool
                if rawStatus == "idle" || rawStatus == "running" {
                    isAwaitingApproval = false
                    hasErrorStatus = false
                } else if rawStatus == "awaiting_approval" {
                    isAwaitingApproval = true
                    hasErrorStatus = false
                } else if rawStatus == "error" || rawStatus == "failed" {
                    isAwaitingApproval = false
                    hasErrorStatus = true
                } else {
                    let statusLower = rawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    isAwaitingApproval = statusLower == "awaiting_approval"
                    hasErrorStatus = statusLower == "error" || statusLower == "failed"
                }

                let isWorking = !hasHandoff && CodeSidebarWorkingClassifier.isWorking(
                    thread: thread,
                    hasActiveRun: isLive,
                    hasPendingApproval: approvalCount > 0 || isAwaitingApproval,
                    hasPendingQuestion: questionCount > 0,
                    hasError: hasErrorStatus
                )
                if isWorking {
                    working.append(thread)
                }

                var effectiveAttention = visualStatus
                if !effectiveAttention.needsAttention && thread.isNeedsReview {
                    effectiveAttention = .completedUnread
                }
                if effectiveAttention.needsAttention {
                    attentionTotal += 1
                    if let current = bestAttention {
                        if effectiveAttention < current {
                            bestAttention = effectiveAttention
                        }
                    } else {
                        bestAttention = effectiveAttention
                    }
                }
            }
        }

        archived.sort { ($0.archiveTimestamp ?? $0.updatedAt) > ($1.archiveTimestamp ?? $1.updatedAt) }
        snoozed.sort { a, b in
            let wa = a.snoozedUntilDate ?? .distantFuture
            let wb = b.snoozedUntilDate ?? .distantFuture
            return wa == wb ? a.id < b.id : wa < wb
        }

        let pinnedIds = CodeThread.pinnedSectionIds(in: listed)

        var groupIdByThreadId: [String: String] = [:]
        for group in sortedGroups {
            for tid in group.threadIds where groupIdByThreadId[tid] == nil {
                groupIdByThreadId[tid] = group.id
            }
        }

        let effectiveListedUnder: [String: String]
        if let listedUnder {
            effectiveListedUnder = listedUnder
        } else {
            var map: [String: String] = [:]
            map.reserveCapacity(projects.count)
            for project in projects where !project.isConversations {
                map[project.id] = project.id
            }
            effectiveListedUnder = map
        }

        // Build canonical navigation order: Working -> Thread Groups -> Pinned -> Projects -> Remaining active.
        let signalLookup: (CodeThread) -> CodeThreadSignals = { thread in
            signalsByThreadId[thread.id] ?? CodeThreadSignals()
        }

        var navIds: [String] = []
        navIds.reserveCapacity(activeListed.count)
        var seenNav = Set<String>()
        seenNav.reserveCapacity(activeListed.count)

        // 1. Working section
        for entry in CodeThread.nestedByTriage(
            working,
            signals: signalLookup,
            stickyThreadId: stickyThreadId,
            stickyStatus: stickyStatus
        ) {
            if seenNav.insert(entry.thread.id).inserted {
                navIds.append(entry.thread.id)
            }
        }

        // 2. Thread Groups (in group sortOrder, preserving group thread order for active non-working threads)
        for group in sortedGroups {
            for tid in group.threadIds {
                guard activeListedIds.contains(tid), seenNav.insert(tid).inserted else { continue }
                navIds.append(tid)
            }
        }

        // 3. Pinned section (remaining active pinned threads not in Working or Thread Groups)
        let remainingPinned = activeListed.filter {
            pinnedIds.contains($0.id) && !seenNav.contains($0.id)
        }
        for entry in CodeThread.nestedByTriage(
            remainingPinned,
            signals: signalLookup,
            stickyThreadId: stickyThreadId,
            stickyStatus: stickyStatus
        ) {
            if seenNav.insert(entry.thread.id).inserted {
                navIds.append(entry.thread.id)
            }
        }

        // 4. Projects (in projects order, each project sorted by nestedByTriage)
        var activeByFolderProject: [String: [CodeThread]] = [:]
        for thread in activeListed where !seenNav.contains(thread.id) {
            if let folderId = effectiveListedUnder[thread.projectId] {
                activeByFolderProject[folderId, default: []].append(thread)
            }
        }
        for project in projects where !project.isConversations {
            guard let candidates = activeByFolderProject[project.id], !candidates.isEmpty else { continue }
            for entry in CodeThread.nestedByTriage(
                candidates,
                signals: signalLookup,
                stickyThreadId: stickyThreadId,
                stickyStatus: stickyStatus
            ) {
                if seenNav.insert(entry.thread.id).inserted {
                    navIds.append(entry.thread.id)
                }
            }
        }

        // 5. Any remaining active listed threads (e.g. threads referencing an unloaded project)
        for thread in activeListed where !seenNav.contains(thread.id) {
            if seenNav.insert(thread.id).inserted {
                navIds.append(thread.id)
            }
        }

        var orderedIndexByThreadId: [String: Int] = [:]
        orderedIndexByThreadId.reserveCapacity(navIds.count)
        for (idx, id) in navIds.enumerated() {
            orderedIndexByThreadId[id] = idx
        }

        func makeIndexedEntry(_ thread: CodeThread, isArchived: Bool, rank: Int) -> IndexedThread {
            let projectName = projectsById[thread.projectId]?.name ?? ""
            let lowerProjectName = lowerProjectNameById[thread.projectId] ?? ""
            let lowerRepoName = lowerRepoNameById[thread.projectId] ?? ""
            let branchText: String
            switch (thread.branch, thread.baseBranch) {
            case (let b?, let base?) where !b.isEmpty && !base.isEmpty:
                branchText = "\(b) \(base)"
            case (let b?, _) where !b.isEmpty:
                branchText = b
            case (_, let base?) where !base.isEmpty:
                branchText = base
            default:
                branchText = ""
            }
            let modelDisplay = CodeModelOption.displayName(for: thread.model)
            let modelText: String
            if thread.model.isEmpty && modelDisplay.isEmpty && thread.provider.isEmpty {
                modelText = ""
            } else {
                var parts: [String] = []
                parts.reserveCapacity(3)
                if !thread.model.isEmpty { parts.append(thread.model) }
                if !modelDisplay.isEmpty { parts.append(modelDisplay) }
                if !thread.provider.isEmpty { parts.append(thread.provider) }
                modelText = parts.joined(separator: " ")
            }
            let metaText: String
            if thread.goal == nil && (thread.linkedPRs?.isEmpty ?? true) && (thread.linkedIssues?.isEmpty ?? true) {
                metaText = ""
            } else {
                var metaParts: [String] = []
                if let goalText = thread.goal?.text, !goalText.isEmpty {
                    metaParts.append(goalText)
                }
                if let prs = thread.linkedPRs {
                    for pr in prs {
                        if let title = pr.title, !title.isEmpty {
                            metaParts.append(title)
                        }
                    }
                }
                if let issues = thread.linkedIssues {
                    for issue in issues {
                        if let title = issue.title, !title.isEmpty {
                            metaParts.append("\(issue.key) \(title)")
                        } else {
                            metaParts.append(issue.key)
                        }
                    }
                }
                metaText = metaParts.joined(separator: " ")
            }
            var snippetParts: [String] = []
            snippetParts.reserveCapacity(3)
            if !projectName.isEmpty { snippetParts.append(projectName) }
            if let branch = thread.branch, !branch.isEmpty { snippetParts.append(branch) }
            if !modelDisplay.isEmpty { snippetParts.append(modelDisplay) }
            let defaultSnippet = snippetParts.joined(separator: " · ")

            return IndexedThread(
                thread: thread,
                projectName: projectName,
                isArchived: isArchived,
                orderRank: rank,
                lowerTitle: thread.title.lowercased(),
                lowerProjectName: lowerProjectName,
                lowerRepoName: lowerRepoName,
                lowerBranch: branchText.isEmpty ? "" : branchText.lowercased(),
                lowerModel: modelText.isEmpty ? "" : modelText.lowercased(),
                lowerMeta: metaText.isEmpty ? "" : metaText.lowercased(),
                defaultSnippet: defaultSnippet
            )
        }

        var listedEntries: [IndexedThread] = []
        listedEntries.reserveCapacity(listed.count)
        for (idx, thread) in listed.enumerated() {
            listedEntries.append(makeIndexedEntry(thread, isArchived: false, rank: idx))
        }
        var archivedEntries: [IndexedThread] = []
        archivedEntries.reserveCapacity(archived.count)
        for (idx, thread) in archived.enumerated() {
            archivedEntries.append(makeIndexedEntry(thread, isArchived: true, rank: listed.count + idx))
        }

        self.activeScheduleIds = activeScheduleIds
        self.listedThreads = listed
        self.archivedThreads = archived
        self.snoozedThreads = snoozed
        self.workingThreads = working
        self.pinnedThreadIds = pinnedIds
        self.orderedNavigationIds = navIds
        self.pendingApprovalCount = pendingApprovalsTotal
        self.attentionCount = attentionTotal
        self.highestAttentionStatus = bestAttention
        self.threadsById = threadsById
        self.projectsById = projectsById
        self.schedulesById = schedulesById
        self.signalsByThreadId = signalsByThreadId
        self.visualStatusByThreadId = visualStatusByThreadId
        self.groupIdByThreadId = groupIdByThreadId
        self.orderedIndexByThreadId = orderedIndexByThreadId
        self.listedEntries = listedEntries
        self.archivedEntries = archivedEntries
    }

    // MARK: - O(1) Lookups

    public func thread(id: String?) -> CodeThread? {
        guard let id else { return nil }
        return threadsById[id]
    }

    public func project(id: String?) -> CodeProject? {
        guard let id else { return nil }
        return projectsById[id]
    }

    public func schedule(id: String?) -> CodeSchedule? {
        guard let id else { return nil }
        return schedulesById[id]
    }

    public func projectName(for projectId: String?) -> String? {
        guard let projectId else { return nil }
        return projectsById[projectId]?.name
    }

    public func projectName(for thread: CodeThread) -> String? {
        projectsById[thread.projectId]?.name
    }

    public func signals(for threadId: String) -> CodeThreadSignals {
        signalsByThreadId[threadId] ?? CodeThreadSignals()
    }

    public func visualStatus(for threadId: String) -> CodeThreadVisualStatus {
        visualStatusByThreadId[threadId] ?? .idle
    }

    public func groupId(forThreadId threadId: String) -> String? {
        groupIdByThreadId[threadId]
    }

    public func adjacentThreadId(from currentId: String?, delta: Int) -> String? {
        guard !orderedNavigationIds.isEmpty, delta != 0 else { return nil }
        if let currentId, let idx = orderedIndexByThreadId[currentId] {
            guard orderedNavigationIds.count > 1 else { return nil }
            let count = orderedNavigationIds.count
            let nextIdx = ((idx + delta) % count + count) % count
            return orderedNavigationIds[nextIdx]
        }
        return delta > 0 ? orderedNavigationIds.first : orderedNavigationIds.last
    }

    // MARK: - Sub-ms Multi-Term UTF-8 Ranked Search

    public func search(
        query rawQuery: String,
        includeArchived: Bool = false,
        limit: Int = 20
    ) -> [CodeCatalogSearchMatch] {
        guard limit > 0 else { return [] }
        let parsed = MorphCatalogSearch.ParsedQuery(rawQuery)

        guard !parsed.isEmpty else {
            var results: [CodeCatalogSearchMatch] = []
            results.reserveCapacity(min(limit, listedEntries.count + (includeArchived ? archivedEntries.count : 0)))
            for entry in listedEntries {
                results.append(CodeCatalogSearchMatch(
                    thread: entry.thread,
                    projectName: entry.projectName,
                    score: 0,
                    snippet: entry.defaultSnippet
                ))
                if results.count >= limit { return results }
            }
            if includeArchived {
                for entry in archivedEntries {
                    results.append(CodeCatalogSearchMatch(
                        thread: entry.thread,
                        projectName: entry.projectName,
                        score: 0,
                        snippet: entry.defaultSnippet
                    ))
                    if results.count >= limit { break }
                }
            }
            return results
        }

        typealias ScoredEntry = (entry: IndexedThread, score: Int)

        @inline(__always)
        func isHigherRanked(_ lhs: ScoredEntry, _ rhs: ScoredEntry) -> Bool {
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.entry.orderRank < rhs.entry.orderRank
        }

        var topMatches: [ScoredEntry] = []
        if limit < 256 {
            topMatches.reserveCapacity(min(limit, listedEntries.count + (includeArchived ? archivedEntries.count : 0)))
            func consider(_ entries: [IndexedThread]) {
                for entry in entries {
                    guard let s = score(entry: entry, query: parsed) else { continue }
                    let candidate: ScoredEntry = (entry, s)
                    if topMatches.count == limit, let worst = topMatches.last, !isHigherRanked(candidate, worst) {
                        continue
                    }
                    var lo = 0
                    var hi = topMatches.count
                    while lo < hi {
                        let mid = (lo + hi) >> 1
                        if isHigherRanked(candidate, topMatches[mid]) {
                            hi = mid
                        } else {
                            lo = mid + 1
                        }
                    }
                    if topMatches.count == limit {
                        topMatches.removeLast()
                    }
                    topMatches.insert(candidate, at: lo)
                }
            }
            consider(listedEntries)
            if includeArchived {
                consider(archivedEntries)
            }
        } else {
            for entry in listedEntries {
                if let s = score(entry: entry, query: parsed) {
                    topMatches.append((entry, s))
                }
            }
            if includeArchived {
                for entry in archivedEntries {
                    if let s = score(entry: entry, query: parsed) {
                        topMatches.append((entry, s))
                    }
                }
            }
            topMatches.sort(by: isHigherRanked)
            if topMatches.count > limit {
                topMatches.removeSubrange(limit...)
            }
        }

        return topMatches.map { item in
            CodeCatalogSearchMatch(
                thread: item.entry.thread,
                projectName: item.entry.projectName,
                score: item.score,
                snippet: item.entry.defaultSnippet
            )
        }
    }

    private func score(entry: IndexedThread, query: MorphCatalogSearch.ParsedQuery) -> Int? {
        var totalScore = 0
        for term in query.terms {
            if entry.lowerTitle.hasPrefix(term.text) {
                totalScore += 120
            } else if MorphCatalogSearch.containsUTF8(term, in: entry.lowerTitle) {
                totalScore += 80
            } else if MorphCatalogSearch.containsUTF8(term, in: entry.lowerProjectName)
                        || MorphCatalogSearch.containsUTF8(term, in: entry.lowerRepoName) {
                totalScore += 50
            } else if MorphCatalogSearch.containsUTF8(term, in: entry.lowerBranch) {
                totalScore += 40
            } else if MorphCatalogSearch.containsUTF8(term, in: entry.lowerModel) {
                totalScore += 25
            } else if MorphCatalogSearch.containsUTF8(term, in: entry.lowerMeta) {
                totalScore += 15
            } else {
                return nil
            }
        }
        totalScore += MorphCatalogSearch.prominenceBonus(for: query, primary: entry.lowerTitle)
        if !entry.isArchived {
            totalScore += 5
        }
        return totalScore
    }

    private static func repoSearchText(for project: CodeProject?) -> String {
        guard let project else { return "" }
        var parts: [String] = []
        if let gh = project.gitHubRepo {
            parts.append(gh)
        }
        if let repoUrl = project.repoUrl, !repoUrl.isEmpty {
            parts.append(repoUrl)
        }
        if !project.workspacePath.isEmpty {
            let folder = URL(fileURLWithPath: project.workspacePath).lastPathComponent
            if !folder.isEmpty {
                parts.append(folder)
            }
        }
        return parts.joined(separator: " ")
    }
}
