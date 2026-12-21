import Foundation
import Observation
import os
import MorphCore
#if os(macOS)
import AppKit
import SystemConfiguration
#else
import UIKit
#endif

extension MorphAppState {
    // MARK: - Morph Code Workspace & Team Login

    /// Stores a value only when it differs. The `@Observable` macro of Swift 6.1, which builds the shipped app,
    /// redraws every view that read a property on each assignment, an equal value included.
    func assignIfChanged<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<MorphAppState, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value {
            self[keyPath: keyPath] = value
        }
    }

    /// Recomputes merged/sorted Morph Code projections once per snapshot update so SwiftUI rows read O(1) arrays & sets.
    /// Each projection is stored only when it changed, so a snapshot that differs in a thread's usage alone redraws the
    /// context meter and nothing else.
    func rebuildCodeCaches() {
        let localProjects = localCodeState?.projects ?? []
        let localThreads = localCodeState?.threads ?? []
        let localSchedules = localCodeState?.schedules ?? []

        assignIfChanged(\.localProjectIds, Set(localProjects.map(\.id)))
        assignIfChanged(\.localThreadIds, Set(localThreads.map(\.id)))
        assignIfChanged(\.localScheduleIds, Set(localSchedules.map(\.id)))
        assignIfChanged(\.localCodeDaemonVersion, localCodeState?.daemonVersion)

        assignIfChanged(\.codeProjects, localProjects)

        var seenThreads = Set<String>(minimumCapacity: localThreads.count)
        var mergedThreads: [CodeThread] = []
        var usageByThread: [String: CodeTokenUsage] = [:]
        mergedThreads.reserveCapacity(localThreads.count)
        for var t in localThreads where seenThreads.insert(t.id).inserted {
            if pendingReadThreadIds.contains(t.id) && t.unreadCount > 0 { t.unreadCount = 0 }
            usageByThread[t.id] = t.usage
            t.usage = nil
            mergedThreads.append(t)
        }
        mergedThreads.sort(by: CodeThread.newestFirst)
        assignIfChanged(\.codeThreads, mergedThreads)
        assignIfChanged(\.codeThreadUsage, usageByThread)

        let now = Date()
        let hiddenProjectIds = Set(localProjects.lazy.filter(\.isConversations).map(\.id))
        // Side chats stay in `codeThreads`, so their panel finds and runs them like any thread, but show only under
        // their parent's side panel.
        var sideChats: [String: [CodeThread]] = [:]
        var mainThreads: [CodeThread] = []
        mainThreads.reserveCapacity(mergedThreads.count)
        for thread in mergedThreads {
            if thread.isSideChat {
                if let parentId = thread.parentThreadId {
                    sideChats[parentId, default: []].append(thread)
                }
            } else {
                mainThreads.append(thread)
            }
        }
        assignIfChanged(\.codeSideChatsByParent, sideChats)
        let visible = hiddenProjectIds.isEmpty
            ? mainThreads
            : mainThreads.filter { !hiddenProjectIds.contains($0.projectId) }
        assignIfChanged(\.visibleCodeThreads, visible)
        assignIfChanged(\.listedCodeThreads, visible.filter { !$0.isEffectivelyArchived })
        assignIfChanged(\.archivedCodeThreads, visible
            .filter(\.isEffectivelyArchived)
            .sorted { ($0.archiveTimestamp ?? $0.updatedAt) > ($1.archiveTimestamp ?? $1.updatedAt) })
        assignIfChanged(\.snoozedCodeThreads, listedCodeThreads
            .filter { $0.isSnoozed(now: now) }
            .sorted { ($0.snoozedUntil ?? "") < ($1.snoozedUntil ?? "") })

        var seenApprovals = Set<String>()
        var mergedApprovals: [CodeApproval] = []
        var byThread: [String: [CodeApproval]] = [:]
        var pendingByThread: [String: Int] = [:]
        for a in (localCodeState?.approvals ?? []) where seenApprovals.insert(a.id).inserted {
            mergedApprovals.append(a)
            byThread[a.threadId, default: []].append(a)
            if a.status == "pending" { pendingByThread[a.threadId, default: 0] += 1 }
        }
        assignIfChanged(\.codeApprovals, mergedApprovals)
        assignIfChanged(\.codeApprovalsByThread, byThread)
        assignIfChanged(\.pendingCodeApprovalCountByThread, pendingByThread)

        var seenQuestions = Set<String>()
        var questionsByThread: [String: [CodeUserQuestion]] = [:]
        for q in (localCodeState?.questions ?? []) where q.status == "pending" && seenQuestions.insert(q.id).inserted {
            questionsByThread[q.threadId, default: []].append(q)
        }
        assignIfChanged(\.pendingCodeQuestionsByThread, questionsByThread)

        if let stickyId = stickyTriageThreadId {
            let stillValid = selectedCodeThreadId == stickyId
                && codeLiveRuns[stickyId] == nil
                && listedCodeThreads.contains(where: { $0.id == stickyId && $0.isActiveForTriage(now: now) && $0.status != "running" })
            if !stillValid {
                stickyTriageThreadId = nil
                stickyTriageStatus = nil
            }
        }
        scheduleNextSnoozeWakeup(now: now)

        assignIfChanged(\.codeArtifacts, localCodeState?.artifacts ?? [])
        assignIfChanged(\.codeAccounts, localCodeState?.accounts ?? [])

        var mergedSchedules = localSchedules
        mergedSchedules.sort { a, b in
            if a.enabled != b.enabled { return a.enabled }
            return (a.nextRunAt ?? a.createdAt) < (b.nextRunAt ?? b.createdAt)
        }
        assignIfChanged(\.codeSchedules, mergedSchedules)

        let localModels = localCodeState?.availableModels ?? []
        assignIfChanged(\.cachedLocalCodeModels, Self.mergedCodeModels(primary: localModels, secondary: []))
    }

    private static func mergedCodeModels(primary: [CodeModelOption], secondary: [CodeModelOption]) -> [CodeModelOption] {
        let dynamic = !primary.isEmpty ? primary : secondary
        guard !dynamic.isEmpty else { return CodeModelOption.catalog }
        var seen = Set<String>(minimumCapacity: dynamic.count + CodeModelOption.catalog.count)
        var result: [CodeModelOption] = []
        result.reserveCapacity(dynamic.count + CodeModelOption.catalog.count)
        for topId in ["auto", "orchestrator"] {
            if let topOpt = dynamic.first(where: { $0.id == topId })
                ?? CodeModelOption.catalog.first(where: { $0.id == topId }) {
                if seen.insert(topOpt.id).inserted {
                    result.append(topOpt)
                }
            }
        }
        for m in dynamic where seen.insert(m.id).inserted {
            result.append(m)
        }
        for m in CodeModelOption.catalog where seen.insert(m.id).inserted {
            result.append(m)
        }
        return result
    }

    public func isLocalCodeProject(_ projectId: String) -> Bool {
        true
    }

    public func isLocalCodeThread(_ threadId: String) -> Bool {
        true
    }

    public func codeTarget(of thread: CodeThread) -> CodeExecutionTarget {
        .local
    }

    public func isLocalCodeSchedule(_ id: String) -> Bool {
        true
    }

    public var localDeviceDisplayName: String {
        Self.systemMacDeviceName()
    }

    public func codeTargetLabel(_ target: CodeExecutionTarget) -> String {
        localDeviceDisplayName
    }

    public func codeTargetShelfLabel(_ target: CodeExecutionTarget) -> String {
        localDeviceDisplayName
    }

    public func codeNewThreadModeLabel(_ mode: CodeNewThreadMode) -> String {
        switch mode {
        case .local: return localDeviceDisplayName
        case .worktree, .cloud: return mode.label
        }
    }

    /// Structured header display model for Morph Code: separates the project/branch prefix from the execution target
    /// so UI headers can place a small target icon inline before the Mac name / `Cloud` instead of beside the title.
    public struct CodeHeaderInfo: Equatable, Sendable {
        public let systemImage: String
        public let isTargetIcon: Bool
        public let title: String
        public let contextPrefix: String
        public let targetLabel: String

        public var context: String {
            [contextPrefix, targetLabel].filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    /// Morph Code's header: the open thread with its project and where it runs, or 예약됨.
    public var codeHeader: CodeHeaderInfo {
        switch codeDestination {
        case .scheduled:
            guard let task = selectedCodeSchedule else {
                return CodeHeaderInfo(
                    systemImage: "clock",
                    isTargetIcon: false,
                    title: L("Scheduled"),
                    contextPrefix: "",
                    targetLabel: ""
                )
            }
            return CodeHeaderInfo(
                systemImage: "clock",
                isTargetIcon: false,
                title: task.title,
                contextPrefix: CodeScheduleCadence.label(for: task.rrule, timezone: task.timezone),
                targetLabel: ""
            )
        case .threads:
            if let draft = codeNewThreadDraft {
                let project = draft.projectId.flatMap { id in codeProjects.first { $0.id == id } }
                return CodeHeaderInfo(
                    systemImage: draft.mode.systemImage,
                    isTargetIcon: true,
                    title: L("New Thread"),
                    contextPrefix: project?.name ?? "",
                    targetLabel: project != nil ? codeNewThreadModeLabel(draft.mode) : ""
                )
            }
            let thread = selectedCodeThread
            let project = codeProjects.first { $0.id == thread?.projectId }
            let target = thread.map { codeTarget(of: $0) }
            let prefix = [project?.name, thread?.branch]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            return CodeHeaderInfo(
                systemImage: target?.systemImage ?? "laptopcomputer",
                isTargetIcon: target != nil,
                title: thread?.title ?? "Morph Code",
                contextPrefix: prefix,
                targetLabel: target.map { codeTargetShelfLabel($0) } ?? ""
            )
        }
    }

    public var availableCodeModels: [CodeModelOption] {
        cachedLocalCodeModels
    }

    /// Thread-scoped model catalog that avoids observing selection state so warm background panes stay isolated.
    public func availableCodeModels(forThreadId threadId: String?) -> [CodeModelOption] {
        cachedLocalCodeModels
    }

    /// Schedules a single lightweight wakeup at the earliest upcoming snooze expiry so expired threads reappear automatically.
    private func scheduleNextSnoozeWakeup(now: Date) {
        snoozeWakeupTask?.cancel()
        snoozeWakeupTask = nil
        let earliest = listedCodeThreads.compactMap { thread -> Date? in
            guard let date = thread.snoozedUntilDate, date > now else { return nil }
            return date
        }.min()
        guard let earliest else { return }
        // Clamp to 12 hours max so very far future snoozes re-check cleanly without long sleep drift.
        let delay = min(max(earliest.timeIntervalSince(now) + 0.5, 0.5), 43_200)
        snoozeWakeupTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.snoozeClockTick &+= 1
            self.rebuildCodeCaches()
        }
    }

    /// Runtime signals used to compute a thread's unified visual triage status.
    public func codeThreadSignals(for thread: CodeThread) -> CodeThreadSignals {
        let run = codeLiveRuns[thread.id]
        let hasApproval = run?.approval != nil || (pendingCodeApprovalCountByThread[thread.id] ?? 0) > 0
        let hasQuestion = run?.question != nil || !(pendingCodeQuestionsByThread[thread.id] ?? []).isEmpty
        return CodeThreadSignals(
            isRunning: run != nil,
            hasPendingApproval: hasApproval,
            hasPendingQuestion: hasQuestion,
            hasBrowserHandoff: false
        )
    }

    /// Single source of truth for a Morph Code thread's visual triage status across sidebar, folder headers, and badges.
    public func codeVisualStatus(of thread: CodeThread) -> CodeThreadVisualStatus {
        thread.visualStatus(signals: codeThreadSignals(for: thread))
    }

    /// Preferred initial thread before the member makes an explicit pick: active (not archived/settled, not snoozed,
    /// not a scheduled run) with pinned threads first, then highest-priority triage thread, then falling back.
    var defaultInitialCodeThread: CodeThread? {
        let now = Date()
        let nonScheduled = listedCodeThreads.filter { !isCodeScheduleRun($0) }
        let active = nonScheduled.filter { $0.isActiveForTriage(now: now) }
        if let pinned = active.first(where: { $0.pinned == true }) {
            return pinned
        }
        return active.first ?? nonScheduled.first
    }

    public var selectedCodeThread: CodeThread? {
        if let id = selectedCodeThreadId, let match = codeThreads.first(where: { $0.id == id }) {
            return match
        }
        // The new-thread screen shows no thread.
        guard codeNewThread == nil else { return nil }
        // Before a pick, the newest active thread in the list that the member started. Scheduled runs wait in 예약됨.
        return defaultInitialCodeThread
    }

    public var pendingCodeApprovalCount: Int {
        codeApprovals.filter { $0.status == "pending" }.count
    }

    /// Active (non-archived, non-snoozed) threads that want the member: awaiting action, failed unread, or completed unread.
    public var codeAttentionCount: Int {
        _ = snoozeClockTick
        let now = Date()
        return listedCodeThreads.filter { thread in
            thread.isActiveForTriage(now: now) && codeVisualStatus(of: thread).needsAttention
        }.count
    }

    /// Highest-priority attention status across active Morph Code threads, for the `Code` tab dot in `MorphModeSwitcher`.
    public var codeHighestAttentionStatus: CodeThreadVisualStatus? {
        _ = snoozeClockTick
        let now = Date()
        var best: CodeThreadVisualStatus?
        for thread in listedCodeThreads where thread.isActiveForTriage(now: now) {
            let status = codeVisualStatus(of: thread)
            guard status.needsAttention else { continue }
            if let current = best {
                if status < current { best = status }
            } else {
                best = status
            }
        }
        return best
    }

    func applyThreadUpdateInMemory(_ updated: CodeThread, isLocal: Bool = true) {
        var updated = updated
        if updated.usage == nil {
            updated.usage = codeThreadUsage[updated.id]
        }
        assignIfChanged(\.localCodeState, localCodeState?.replacingThread(updated))
    }

    func applyMinorThreadUpdateInMemory(_ updated: CodeThread, isLocal: Bool = true) {
        suppressCodeStateDiskCache = true
        defer { suppressCodeStateDiskCache = false }
        applyThreadUpdateInMemory(updated, isLocal: true)
    }

    func refreshCodeStateQuietly() async {
        await refreshLocalCodeStateOnly(hydrateSelected: false)
    }

    public func refreshCodeState() async {
        await refreshLocalCodeStateOnly(hydrateSelected: true)
    }

    public var isSyncingRemoteCodeWorkspace: Bool {
        false
    }

    public func codeThreadSyncSource(for threadId: String) -> CodeThreadSyncSource {
        .localBridge
    }

    private func refreshLocalCodeStateOnly(hydrateSelected: Bool) async {
        let previousShown = selectedCodeThread
        localCodeWorkspaceSyncCount += 1
        assignIfChanged(\.isSyncingLocalCodeWorkspace, true)
        defer {
            localCodeWorkspaceSyncCount = max(0, localCodeWorkspaceSyncCount - 1)
            assignIfChanged(\.isSyncingLocalCodeWorkspace, localCodeWorkspaceSyncCount > 0)
        }
        if let localSnap = await fetchLocalCodeStateIfAvailable() {
            assignIfChanged(\.localCodeState, localSnap)
            assignIfChanged(\.localBridgeOnline, true)
            syncCodeSearchAndApprovalRulesFromState()
            reconcileStaleCodeLiveRuns()
            attachRunningCodeThreads()
            if hydrateSelected {
                scheduleSelectedCodeThreadHydration(forLocalSource: true)
            } else {
                reloadSelectedCodeThreadIfChanged(previousShown: previousShown, in: localSnap)
            }
            scheduleLocalSQLiteMessagePrewarm()
            scheduleLocalBridgePrefetch(from: localSnap)
        }
    }

    /// Reloads the open thread when a freshly arrived snapshot updated it or its messages have not loaded yet.
    private func reloadSelectedCodeThreadIfChanged(previousShown: CodeThread?, in snapshot: MorphCodeStateSnapshot) {
        guard let shown = selectedCodeThread, codeLiveRuns[shown.id] == nil,
              let current = snapshot.threads.first(where: { $0.id == shown.id }) else {
            return
        }
        let needsLoad = CodeThreadSyncPresentation.shouldReloadOnSnapshot(
            updatedAtChanged: current.updatedAt != previousShown?.updatedAt,
            hasMessages: !(codeMessagesByThread[current.id]?.isEmpty ?? true),
            hasSyncedOnce: codeSyncedMessageThreadIds.contains(current.id),
            hasLoadError: codeMessageLoadErrorByThread[current.id] != nil,
            isLoading: codeLoadingMessageThreadIds.contains(current.id)
        )
        guard needsLoad else { return }
        Task {
            await hydrateAndLoadCodeMessages(threadId: current.id)
            markCodeThreadReadIfViewing(current.id)
        }
    }

    /// Updates selection from the refreshed workspace immediately and hydrates the selected thread's messages
    /// in the background only when this source owns it, so pull-to-refresh never stalls on a slow thread load
    /// or fires duplicate fetches for the same thread.
    private func scheduleSelectedCodeThreadHydration(forLocalSource isLocalSource: Bool) {
        if codeNewThread == nil {
            let currentMatch = selectedCodeThreadId.flatMap { id in codeThreads.first(where: { $0.id == id }) }
            let preferred = defaultInitialCodeThread
            var nextThreadId = selectedCodeThreadId
            if currentMatch == nil {
                nextThreadId = preferred?.id
            } else if !didUserSelectCodeThread,
                      let currentMatch,
                      !currentMatch.isActiveForTriage(),
                      let preferred,
                      preferred.isActiveForTriage(),
                      preferred.id != currentMatch.id {
                nextThreadId = preferred.id
            }
            if nextThreadId != selectedCodeThreadId {
                saveCurrentCodeDraft()
                selectedCodeThreadId = nextThreadId
                restoreCurrentCodeDraft()
            }
        }
        guard let current = selectedCodeThread, isLocalCodeThread(current.id) == isLocalSource else { return }
        if codeLiveRuns[current.id] == nil {
            adoptComposerSettings(of: current)
        }
        hydrateCachedCodeMessagesIfNeeded(threadId: current.id)
        let threadId = current.id
        Task { [weak self] in
            guard let self else { return }
            await self.loadCodeMessages(threadId: threadId)
            self.markCodeThreadReadIfViewing(threadId)
        }
    }

    /// Sets the composer to the model, place, permission mode and effort the thread last ran with.
    func adoptComposerSettings(of thread: CodeThread) {
        selectedCodeModel = thread.model
        selectedCodeTarget = codeTarget(of: thread)
        if let mode = thread.accessMode {
            selectedCodeAccessMode = mode
        }
        if let effort = thread.reasoningEffort {
            selectedCodeEffort = effort
        }
    }

    /// Shows the member's Mac workspace that just arrived: what the Mac sent a phone, or this Mac's bridge after it
    /// changed. Turns that started there are followed, and the open thread's conversation reloads when the Mac
    /// changed it or when its messages have not loaded yet (for example right after a bridge restart).
    func applyMacWorkspace(_ snapshot: MorphCodeStateSnapshot) {
        let previousShown = selectedCodeThread
        assignIfChanged(\.localCodeState, snapshot)
        assignIfChanged(\.localBridgeOnline, true)
        reconcileStaleCodeLiveRuns()
        attachRunningCodeThreads()
        reloadSelectedCodeThreadIfChanged(previousShown: previousShown, in: snapshot)
        scheduleLocalSQLiteMessagePrewarm()
        scheduleLocalBridgePrefetch(from: snapshot)
    }

    /// Background-warms up to 6 active local sidebar threads sequentially from the loopback daemon off `@MainActor`
    /// (decoding, merging, diffing, and prewarming Markdown/syntax caches) so even the first click on any recent
    /// session opens straight from warm RAM with zero HTTP fetch or main-thread JSON/Markdown work.
    func scheduleLocalBridgePrefetch(from snapshot: MorphCodeStateSnapshot) {
        localBridgePrefetchTask?.cancel()
        guard localBridgeOnline else {
            localBridgePrefetchTask = nil
            return
        }
        let hiddenProjectIds = Set(snapshot.projects.lazy.filter(\.isConversations).map(\.id))
        let candidates = snapshot.threads
            .filter { !$0.isEffectivelyArchived && !$0.isSnoozed && !$0.isSideChat && !hiddenProjectIds.contains($0.projectId) }
            .sorted { a, b in
                let aPriority = (a.unreadCount > 0 || a.status == "running" || a.status == "awaiting_approval") ? 0 : 1
                let bPriority = (b.unreadCount > 0 || b.status == "running" || b.status == "awaiting_approval") ? 0 : 1
                if aPriority != bPriority { return aPriority < bPriority }
                return CodeThread.newestFirst(a, b)
            }
            .prefix(6)
            .filter { thread in
                let hasWarm = !(codeMessagesByThread[thread.id]?.isEmpty ?? true)
                let syncedAt = codeSyncedThreadUpdatedAt[thread.id]
                return (!hasWarm || syncedAt != thread.updatedAt) && codeLiveRuns[thread.id] == nil
            }
        guard !candidates.isEmpty else {
            localBridgePrefetchTask = nil
            return
        }
        let candidateList = Array(candidates)
        localBridgePrefetchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            for thread in candidateList {
                guard !Task.isCancelled, let self, self.localBridgeOnline else { return }
                if self.codeMessageLoadTasks[thread.id] != nil { continue }
                if !(self.codeMessagesByThread[thread.id]?.isEmpty ?? true),
                   self.codeSyncedThreadUpdatedAt[thread.id] == thread.updatedAt {
                    continue
                }
                guard let res = try? await self.codeTransport(local: true).fetchCodeMessagesPage(
                    threadId: thread.id,
                    before: nil,
                    limit: 80
                ) else {
                    continue
                }
                guard !Task.isCancelled else { return }
                let existing = self.codeMessagesByThread[thread.id] ?? self.prewarmedCodeMessagesByThread[thread.id] ?? []
                let existingHasMore = self.codeThreadHasMoreByThread[thread.id]
                let latest = res.messages
                let latestHasMore = res.hasMore ?? false
                let latestTotalCount = res.totalCount
                let (merged, messagesChanged) = await Task.detached(priority: .utility) {
                    let merged = CodeMessagePagination.mergeLatestPage(
                        existing: existing,
                        existingHasMore: existingHasMore,
                        latest: latest,
                        latestHasMore: latestHasMore,
                        latestTotalCount: latestTotalCount
                    )
                    let changed = existing != merged.messages
                    MorphMarkdownText.prewarm(messages: merged.messages, tailLimit: 12, linkFiles: true)
                    return (merged, changed)
                }.value
                guard !Task.isCancelled else { return }
                self.codeSyncedThreadUpdatedAt[thread.id] = res.thread.updatedAt
                self.codeSyncedMessageThreadIds.insert(thread.id)
                if self.codeThreadHasMoreByThread[thread.id] != merged.hasMore {
                    self.codeThreadHasMoreByThread[thread.id] = merged.hasMore
                }
                if self.codeThreadTotalCountByThread[thread.id] != merged.totalCount {
                    self.codeThreadTotalCountByThread[thread.id] = merged.totalCount
                }
                if self.selectedCodeThreadId == thread.id {
                    if messagesChanged {
                        self.codeMessagesByThread[thread.id] = merged.messages
                    }
                    self.prewarmedCodeMessagesByThread.removeValue(forKey: thread.id)
                } else {
                    self.prewarmedCodeMessagesByThread[thread.id] = merged.messages
                }
                if messagesChanged {
                    self.store.cacheCodeMessagesAsync(merged.messages, threadId: thread.id)
                    self.store.indexCodeMessagesAsync(
                        threadId: thread.id,
                        projectId: res.thread.projectId,
                        threadTitle: res.thread.title,
                        messages: merged.messages
                    )
                }
            }
        }
    }

    /// Decodes cached SQLite conversations and prewarms Markdown/syntax caches off the main thread for active
    /// sidebar threads so first-time switches hydrate from RAM and warm render caches with zero synchronous stalls.
    func scheduleLocalSQLiteMessagePrewarm() {
        let prioritized = listedCodeThreads.filter { !$0.isSnoozed } + listedCodeThreads.filter(\.isSnoozed)
        let candidateIds = prioritized
            .prefix(30)
            .map(\.id)
            .filter { id in
                (codeMessagesByThread[id]?.isEmpty ?? true)
                    && (prewarmedCodeMessagesByThread[id]?.isEmpty ?? true)
            }
        guard !candidateIds.isEmpty else { return }
        sqliteMessagePrewarmTask?.cancel()
        let store = self.store
        sqliteMessagePrewarmTask = Task { [weak self] in
            let decoded: [String: [CodeMessage]] = await Task.detached(priority: .utility) {
                var result: [String: [CodeMessage]] = [:]
                result.reserveCapacity(candidateIds.count)
                var prewarmedMarkdownCount = 0
                for id in candidateIds {
                    if Task.isCancelled { break }
                    if let cached = try? store.cachedCodeMessages(threadId: id), !cached.isEmpty {
                        result[id] = cached
                        if prewarmedMarkdownCount < 10 {
                            MorphMarkdownText.prewarm(messages: cached, tailLimit: 12, linkFiles: true)
                            prewarmedMarkdownCount += 1
                        }
                    }
                }
                return result
            }.value
            guard !Task.isCancelled, let self, !decoded.isEmpty else { return }
            for (id, msgs) in decoded where (self.codeMessagesByThread[id]?.isEmpty ?? true) {
                self.prewarmedCodeMessagesByThread[id] = msgs
            }
        }
    }

    /// Synchronously prepares selection state and local-cache hydration before pushing/opening a thread view so
    /// drafts are saved under the previous thread and cached messages render on frame 0 without a blank flash.
    public func prepareSelectCodeThread(_ thread: CodeThread) {
        if selectedCodeThreadId != thread.id || codeNewThread != nil {
            saveCurrentCodeDraft()
        }
        codeDestination = .threads
        codeNewThread = nil
        pendingDraftCodeRun = nil
        selectedCodeThreadId = thread.id
        didUserSelectCodeThread = true
        restoreCurrentCodeDraft()
        hydrateCachedCodeMessagesIfNeeded(threadId: thread.id)
    }

    public func selectCodeThread(_ thread: CodeThread, alreadyPrepared: Bool = false) async {
        if !alreadyPrepared {
            prepareSelectCodeThread(thread)
        }
        let latest = codeThreads.first(where: { $0.id == thread.id }) ?? thread
        let hasFreshCache = !(codeMessagesByThread[thread.id]?.isEmpty ?? true)
            && codeSyncedThreadUpdatedAt[thread.id] == latest.updatedAt
        let priorStatus = codeVisualStatus(of: latest)
        if priorStatus == .completedUnread || priorStatus == .failed {
            stickyTriageThreadId = latest.id
            stickyTriageStatus = priorStatus
        } else if stickyTriageThreadId != latest.id {
            stickyTriageThreadId = nil
            stickyTriageStatus = nil
        }
        keptUnreadThreadId = nil
        selectedCodeModel = thread.model
        selectedCodeTarget = codeTarget(of: thread)
        selectedCodeAccessMode = thread.accessMode ?? .defaultPermissions
        selectedCodeEffort = thread.reasoningEffort ?? .medium
        markCodeThreadReadIfViewing(thread.id)
        if !hasFreshCache || codeMessageLoadErrorByThread[thread.id] != nil {
            await loadCodeMessages(threadId: thread.id)
        }
    }

    private static let maxInMemoryCodeMessageThreads = 20

    /// Records a thread as recently viewed and evicts cold inactive threads from RAM (they remain in SQLite WAL).
    func touchCodeMessageCache(threadId: String) {
        codeMessageAccessOrder.removeAll { $0 == threadId }
        codeMessageAccessOrder.append(threadId)
        guard codeMessagesByThread.count > Self.maxInMemoryCodeMessageThreads else { return }
        var idx = 0
        while codeMessagesByThread.count > Self.maxInMemoryCodeMessageThreads, idx < codeMessageAccessOrder.count {
            let candidate = codeMessageAccessOrder[idx]
            if candidate == threadId
                || candidate == selectedCodeThreadId
                || codeLiveRuns[candidate] != nil {
                idx += 1
                continue
            }
            codeMessagesByThread.removeValue(forKey: candidate)
            codeSyncedMessageThreadIds.remove(candidate)
            codeMessageAccessOrder.remove(at: idx)
        }
    }

    /// Populates `codeMessagesByThread[threadId]` from prewarmed RAM or local SQLite cache if memory does not hold messages yet.
    public func hydrateCachedCodeMessagesIfNeeded(threadId: String) {
        if codeMessagesByThread[threadId]?.isEmpty ?? true {
            if let prewarmed = prewarmedCodeMessagesByThread.removeValue(forKey: threadId), !prewarmed.isEmpty {
                codeMessagesByThread[threadId] = prewarmed
                codeMessageLoadErrorByThread[threadId] = nil
            } else if let cached = try? store.cachedCodeMessages(threadId: threadId), !cached.isEmpty {
                codeMessagesByThread[threadId] = cached
                codeMessageLoadErrorByThread[threadId] = nil
            }
        }
        if codeMessagesByThread[threadId] != nil {
            touchCodeMessageCache(threadId: threadId)
        }
    }

    /// Hydrates cached messages immediately and refreshes the latest page from the bridge or server.
    public func hydrateAndLoadCodeMessages(threadId: String) async {
        hydrateCachedCodeMessagesIfNeeded(threadId: threadId)
        await loadCodeMessages(threadId: threadId)
    }

    public func loadCodeMessages(threadId: String) async {
        hydrateCachedCodeMessagesIfNeeded(threadId: threadId)
        codeMessageLoadTasks[threadId]?.cancel()
        let seq = (codeMessageLoadSeq[threadId] ?? 0) + 1
        codeMessageLoadSeq[threadId] = seq
        codeLoadingMessageThreadIds.insert(threadId)
        codeMessageLoadErrorByThread[threadId] = nil
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.codeMessageLoadSeq[threadId] == seq {
                    self.codeLoadingMessageThreadIds.remove(threadId)
                    self.codeMessageLoadTasks[threadId] = nil
                }
            }
            do {
                let res = try await self.codeTransport(local: true)
                    .fetchCodeMessagesPage(threadId: threadId, before: nil, limit: 80)
                guard !Task.isCancelled, seq >= (self.codeMessageAppliedSeq[threadId] ?? 0) else { return }
                let existing = self.codeMessagesByThread[threadId] ?? []
                let existingHasMore = self.codeThreadHasMoreByThread[threadId]
                let latest = res.messages
                let latestHasMore = res.hasMore ?? false
                let latestTotalCount = res.totalCount
                let (merged, messagesChanged) = await Task.detached(priority: .utility) {
                    let merged = CodeMessagePagination.mergeLatestPage(
                        existing: existing,
                        existingHasMore: existingHasMore,
                        latest: latest,
                        latestHasMore: latestHasMore,
                        latestTotalCount: latestTotalCount
                    )
                    let changed = existing != merged.messages
                    if changed {
                        MorphMarkdownText.prewarm(messages: merged.messages, tailLimit: 12, linkFiles: true)
                    }
                    return (merged, changed)
                }.value
                guard !Task.isCancelled, seq >= (self.codeMessageAppliedSeq[threadId] ?? 0) else { return }
                self.codeMessageAppliedSeq[threadId] = seq
                if messagesChanged {
                    self.codeMessagesByThread[threadId] = merged.messages
                }
                self.prewarmedCodeMessagesByThread.removeValue(forKey: threadId)
                self.codeSyncedMessageThreadIds.insert(threadId)
                self.codeSyncedThreadUpdatedAt[threadId] = res.thread.updatedAt
                self.touchCodeMessageCache(threadId: threadId)
                self.codeMessageLoadErrorByThread[threadId] = nil
                if self.codeThreadHasMoreByThread[threadId] != merged.hasMore {
                    self.codeThreadHasMoreByThread[threadId] = merged.hasMore
                }
                if self.codeThreadTotalCountByThread[threadId] != merged.totalCount {
                    self.codeThreadTotalCountByThread[threadId] = merged.totalCount
                }
                if messagesChanged {
                    self.store.cacheCodeMessagesAsync(merged.messages, threadId: threadId)
                    self.store.indexCodeMessagesAsync(threadId: threadId, projectId: res.thread.projectId, threadTitle: res.thread.title, messages: merged.messages)
                }
            } catch is CancellationError {
                // Superseded by a newer load for the same thread.
            } catch let urlError as URLError where urlError.code == .cancelled {
                // Superseded by a newer load for the same thread.
            } catch {
                // Keep any cached conversation on screen; record the failure only when nothing is loaded yet.
                if self.codeMessageLoadSeq[threadId] == seq, (self.codeMessagesByThread[threadId]?.isEmpty ?? true) {
                    self.codeMessageLoadErrorByThread[threadId] = error.localizedDescription
                }
            }
        }
        codeMessageLoadTasks[threadId] = task
        await task.value
    }

    /// Adds a folder on the member's Mac as a project named after it, or finds the member's project for that folder,
    /// and opens the new-thread screen in it. A phone or iPad adds it through the Mac it reaches.
    public func addCodeProject(folder path: String) async {
        do {
            let transport = try await codeTransport(local: true)
            let project = try await transport.createCodeProject(
                name: URL(fileURLWithPath: path).lastPathComponent,
                workspacePath: path,
                repoUrl: nil,
                defaultTarget: .local,
                defaultModel: selectedCodeModel
            )
            await refreshCodeState()
            startNewCodeThread(projectId: project.id)
        } catch {
            showError(L("Couldn't add project. %@", error.localizedDescription))
        }
    }

    /// Lets the member pick a folder to add as a project, then opens the new-thread screen in it. When targeting this
    /// Mac locally on macOS, opens the native folder panel; when targeting a remote Mac (on iOS or macOS), browses
    /// that Mac's folders over the relay.
    public func pickCodeFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add Project"
        let newestProject = codeFolderProjects.max { $0.createdAt < $1.createdAt }
        if let newestProject {
            panel.directoryURL = URL(fileURLWithPath: newestProject.workspacePath).deletingLastPathComponent()
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await addCodeProject(folder: url.path) }
    }

    public func deleteCodeProject(id: String) async {
        do {
            try await codeTransport(local: true).deleteCodeProject(id: id)
        } catch SyncError.httpStatus(404, _) {
        } catch {
            showError(L("Failed to remove project: %@", error.localizedDescription))
            return
        }
        let threadIds = codeThreads.filter { $0.projectId == id }.map(\.id)
        for threadId in threadIds {
            forgetCodeThread(threadId)
        }
        localCodeState = localCodeState?.removingProject(id)
        if codeNewThread?.projectId == id {
            codeNewThread = nil
        }
        showInfo(L("Removed project."))
        await refreshCodeState()
    }

    func defaultCodeNewThreadMode(projectId: String?) -> CodeNewThreadMode {
        codeNewThreadChoices(projectId: projectId).first ?? .local
    }

    /// Opens the new-thread screen for a folder project, set to the first way of working that fits, or with no
    /// project while the member has none.
    public func startNewCodeThread(projectId: String?) {
        saveCurrentCodeDraft()
        codeDestination = .threads
        selectedCodeThreadId = nil
        pendingDraftCodeRun = nil
        keptUnreadThreadId = nil
        let mode = defaultCodeNewThreadMode(projectId: projectId)
        codeNewThread = CodeNewThreadDraft(projectId: projectId, mode: mode)
        codeNewThreadBaseBranch = nil
        selectedCodeTarget = mode.target
        restoreCurrentCodeDraft()
    }

    /// Opens the new-thread screen where the member is: the project of the new-thread screen or of the open thread,
    /// else the first project in the sidebar.
    public func startNewCodeThreadHere() {
        let threadProjectId = selectedCodeThread.flatMap { codeListedProjectIds[$0.projectId] }
        startNewCodeThread(projectId: codeNewThreadDraft?.projectId ?? threadProjectId ?? codeFolderProjects.first?.id)
    }

    /// What the new-thread screen shows: the thread the member opened it for, or one in the first project in the
    /// sidebar while no thread is open.
    public var codeNewThreadDraft: CodeNewThreadDraft? {
        if let codeNewThread {
            return codeNewThread
        }
        guard selectedCodeThread == nil else { return nil }
        let projectId = codeFolderProjects.first?.id
        return CodeNewThreadDraft(projectId: projectId, mode: defaultCodeNewThreadMode(projectId: projectId))
    }

    /// The ways a new thread can work in the project, none before a project is picked.
    public func codeNewThreadChoices(projectId: String?) -> [CodeNewThreadMode] {
        guard let projectId else { return [] }
        let isGitRepo = codeGitStatusByProject[projectId]?.isRepo ?? false
        let onGitHub = codeProjects.first { $0.id == projectId }?.gitHubRepo != nil
        return CodeNewThreadMode.choices(projectOnMac: isLocalCodeProject(projectId), isGitRepo: isGitRepo, onGitHub: onGitHub)
    }

    public func setCodeNewThreadMode(_ mode: CodeNewThreadMode) {
        var draft = codeNewThreadDraft ?? CodeNewThreadDraft(projectId: nil, mode: mode)
        draft.mode = mode
        codeNewThread = draft
        selectedCodeTarget = mode.target
    }

    /// Folder projects, from the Mac and the server, in fixed user-controlled order. The projects the servers keep
    /// for conversations stay hidden, and so does the server's clone of a Mac project's GitHub repository, whose
    /// threads list under the Mac project.
    public var codeFolderProjects: [CodeProject] {
        let listed = codeListedProjectIds
        let folders = codeProjects.filter { listed[$0.id] == $0.id }
        return CodeProject.ordered(folders, savedIds: codeProjectOrder)
    }

    /// Reorders a project folder via drag-and-drop and persists the fixed order locally.
    public func reorderCodeProject(moving sourceId: String, to targetId: String) {
        let currentIds = codeFolderProjects.map(\.id)
        let updated = CodeProject.reorderedIds(current: currentIds, moving: sourceId, to: targetId)
        guard updated != codeProjectOrder else { return }
        codeProjectOrder = updated
    }

    /// Toggles a project folder's collapsed state and persists it locally.
    public func toggleCodeProjectCollapsed(_ projectId: String) {
        if collapsedCodeProjectIds.contains(projectId) {
            collapsedCodeProjectIds.remove(projectId)
        } else {
            collapsedCodeProjectIds.insert(projectId)
        }
    }

    /// The folder project each project's threads list under in the sidebar, by project id: the project itself, or for
    /// the server's clone of a Mac project's GitHub repository the Mac project. The conversations projects have none.
    public var codeListedProjectIds: [String: String] {
        let projects = codeProjects
        var macProjectByRepo: [String: String] = [:]
        for project in projects where isLocalCodeProject(project.id) {
            if let repo = project.gitHubRepo, macProjectByRepo[repo] == nil {
                macProjectByRepo[repo] = project.id
            }
        }
        var listed: [String: String] = [:]
        for project in projects where !project.isConversations {
            let macProjectId = isLocalCodeProject(project.id) ? nil : project.gitHubRepo.flatMap { macProjectByRepo[$0] }
            listed[project.id] = macProjectId ?? project.id
        }
        return listed
    }

    /// Makes the thread the new-thread screen describes and opens it. It returns nil after telling the member why
    /// it could not, or while the thread is still being made.
    func createDraftedCodeThread(_ draft: CodeNewThreadDraft) async -> CodeThread? {
        guard !isCreatingDraftedThread else { return nil }
        guard let projectId = draft.projectId else {
            showError(L("Add a project folder first to start a thread."))
            return nil
        }
        isCreatingDraftedThread = true
        defer { isCreatingDraftedThread = false }
        do {
            let thread = try await codeTransport(local: true).createCodeThread(
                projectId: projectId,
                title: L("New Thread"),
                model: selectedCodeModel,
                executionTarget: .local,
                accessMode: selectedCodeAccessMode,
                reasoningEffort: selectedCodeEffort,
                worktree: draft.mode == .worktree,
                baseBranch: draft.mode == .worktree ? codeNewThreadBaseBranch : nil,
                titleStyle: codeTitleStyle,
                titleFormat: codeTitleFormat
            )
            applyThreadUpdateInMemory(thread, isLocal: true)
            codeSyncedMessageThreadIds.insert(thread.id)
            codeNewThread = nil
            selectedCodeThreadId = thread.id
            didUserSelectCodeThread = true
            return thread
        } catch {
            showError(L("Failed to start thread: %@", error.localizedDescription))
            return nil
        }
    }

    public func deleteCodeThread(id: String) async {
        endCodeRun(id)
        do {
            try await codeTransport(local: true).deleteCodeThread(id: id)
        } catch SyncError.httpStatus(404, _) {
        } catch {
            attachRunningCodeThreads()
            showError(L("Failed to delete thread: %@", error.localizedDescription))
            return
        }
        removeDeletedCodeThread(id, isLocal: true)
        showInfo(L("Deleted thread."))
        await refreshCodeState()
    }

    func removeDeletedCodeThread(_ id: String, isLocal: Bool = true) {
        forgetCodeThread(id)
        localCodeState = localCodeState?.removingThread(id)
    }

    func forgetCodeThread(_ id: String) {
        endCodeRun(id)
        codeMessagesByThread.removeValue(forKey: id)
        codeMessageLoadSeq.removeValue(forKey: id)
        codeMessageAppliedSeq.removeValue(forKey: id)
        codeLoadingMessageThreadIds.remove(id)
        codeSyncedMessageThreadIds.remove(id)
        codeMessageLoadErrorByThread.removeValue(forKey: id)
        codeDraftsByKey.removeValue(forKey: CodeComposerDraftKey.thread(id))
        store.forgetCodeThreadAsync(threadId: id)
        if selectedCodeThreadId == id {
            selectedCodeThreadId = nil
            restoreCurrentCodeDraft()
        }
        if keptUnreadThreadId == id {
            keptUnreadThreadId = nil
        }
        if stickyTriageThreadId == id {
            stickyTriageThreadId = nil
            stickyTriageStatus = nil
        }
        pendingReadThreadIds.remove(id)
        if codeTurnErrorBanner?.threadId == id {
            codeTurnErrorBanner = nil
        }
    }

    // MARK: - Morph Code Scheduled Tasks

    /// The task 예약됨 shows: the one picked, or the first task.
    public var selectedCodeSchedule: CodeSchedule? {
        let schedules = codeSchedules
        return schedules.first { $0.id == selectedCodeScheduleId } ?? schedules.first
    }

    /// Whether a thread is a run of a task that still exists. Such threads live in 예약됨, and go back to their
    /// project's list once their task is deleted.
    public func isCodeScheduleRun(_ thread: CodeThread) -> Bool {
        guard let scheduleId = thread.scheduleId else { return false }
        return codeSchedules.contains { $0.id == scheduleId }
    }

    /// Whether 예약됨 is open: its list in the sidebar, with a task or one of the task's runs in the main area.
    public var isCodeScheduledOpen: Bool {
        switch codeDestination {
        case .scheduled:
            return true
        case .threads:
            return selectedCodeThread.map(isCodeScheduleRun) ?? false
        }
    }

    /// Where a task's runs are: each run's own thread, newest first, or the one thread a task in a thread runs in.
    /// Archived threads wait in the archive until a new run brings them back.
    public func codeRunThreads(of schedule: CodeSchedule) -> [CodeThread] {
        if let threadId = schedule.threadId {
            return listedCodeThreads.filter { $0.id == threadId }
        }
        return listedCodeThreads.filter { $0.scheduleId == schedule.id }.sorted { $0.createdAt > $1.createdAt }
    }

    /// Opens 예약됨 on a task, or on the task picked last. Coming from a thread, it remembers it for the way back.
    public func openCodeScheduled(_ scheduleId: String? = nil) {
        if !isCodeScheduledOpen {
            codeThreadBeforeScheduled = selectedCodeThreadId
        }
        if let scheduleId {
            selectedCodeScheduleId = scheduleId
        }
        codeDestination = .scheduled
    }

    /// Leaves 예약됨 for the thread open before it, else the newest active thread the member started.
    public func closeCodeScheduled() async {
        let previous = codeThreads.first { $0.id == codeThreadBeforeScheduled && $0.isActiveForTriage() && !isCodeScheduleRun($0) }
        if let thread = previous ?? listedCodeThreads.first(where: { !isCodeScheduleRun($0) && $0.isActiveForTriage() }) {
            await selectCodeThread(thread)
        } else {
            saveCurrentCodeDraft()
            selectedCodeThreadId = nil
            codeDestination = .threads
            restoreCurrentCodeDraft()
        }
    }

    /// Opens the scheduled task editor on a task to change, or on a new task that runs in a thread.
    public func editCodeSchedule(_ schedule: CodeSchedule? = nil, threadId: String? = nil) {
        codeScheduleDraft = CodeScheduleDraft(schedule: schedule, threadId: threadId)
    }

    /// Saves the editor's task where it runs: this Mac's bridge for a local project, otherwise the cloud server.
    /// The saved task becomes the one 예약됨 shows. Returns whether it saved, so the editor stays open with the
    /// member's input after a refusal.
    public func saveCodeSchedule(_ input: CodeScheduleInput, editing schedule: CodeSchedule?) async -> Bool {
        let isLocal = schedule.map { isLocalCodeSchedule($0.id) } ?? isLocalCodeProject(input.projectId ?? "")
        do {
            let transport = try await codeTransport(local: isLocal)
            let saved: CodeSchedule
            if let schedule {
                saved = try await transport.updateCodeSchedule(id: schedule.id, input)
            } else {
                saved = try await transport.createCodeSchedule(input)
            }
            await refreshCodeStateQuietly()
            selectedCodeScheduleId = saved.id
            let when = CodeScheduleCadence.label(for: saved.rrule, timezone: saved.timezone)
            showInfo(saved.enabled ? L("Runs %@.", when) : L("Schedule saved. It's turned off and won't run."))
            return true
        } catch {
            showError(L("Couldn't save schedule. %@", error.localizedDescription))
            return false
        }
    }

    public func setCodeScheduleEnabled(_ schedule: CodeSchedule, _ enabled: Bool) async {
        do {
            let transport = try await codeTransport(local: isLocalCodeSchedule(schedule.id))
            _ = try await transport.updateCodeSchedule(id: schedule.id, CodeScheduleInput(enabled: enabled))
            await refreshCodeStateQuietly()
        } catch {
            showError(enabled
                ? L("Failed to enable schedule: %@", error.localizedDescription)
                : L("Failed to disable schedule: %@", error.localizedDescription))
        }
    }

    /// Active recurring schedules (`/loop`) pinned to a specific thread.
    public func activeCodeLoops(for threadId: String) -> [CodeSchedule] {
        codeSchedules.filter { $0.enabled && $0.threadId == threadId }
    }

    /// Executes a parsed `/loop` command directly against morphcode's unified scheduler.
    public func handleCodeLoopCommand(
        _ command: CodeLoopCommand,
        thread: CodeThread?,
        project: CodeProject?,
        model: String,
        effort: CodeReasoningEffort,
        accessMode: CodeAccessMode
    ) async {
        switch command {
        case .help(let message):
            showInfo(message)
        case .stop:
            guard let threadId = thread?.id else {
                showInfo(L("No thread with an active loop to stop."))
                return
            }
            let loops = activeCodeLoops(for: threadId)
            guard !loops.isEmpty else {
                showInfo(L("No recurring loop is running in this thread."))
                return
            }
            var stopped = 0
            for loop in loops {
                do {
                    let transport = try await codeTransport(local: isLocalCodeSchedule(loop.id))
                    _ = try await transport.updateCodeSchedule(id: loop.id, CodeScheduleInput(enabled: false))
                    stopped += 1
                } catch {
                    showError(L("Couldn't stop loop. %@", error.localizedDescription))
                }
            }
            await refreshCodeStateQuietly()
            if stopped > 0 {
                showInfo(L("Stopped %@ recurring loop(s) in this thread.", stopped))
            }
        case .start(let rrule, let intervalLabel, let prompt):
            guard let projectId = thread?.projectId ?? project?.id else {
                showError(L("Select a project folder before starting a recurring loop."))
                return
            }
            let isLocal = thread.map { isLocalCodeThread($0.id) } ?? isLocalCodeProject(projectId)
            let trimmedTitle = String(prompt.prefix(48))
            let input = CodeScheduleInput(
                title: trimmedTitle,
                prompt: prompt,
                projectId: projectId,
                threadId: thread?.id,
                rrule: rrule,
                timezone: TimeZone.current.identifier,
                model: model,
                reasoningEffort: effort,
                accessMode: accessMode,
                enabled: true
            )
            do {
                let transport = try await codeTransport(local: isLocal)
                _ = try await transport.createCodeSchedule(input)
                await refreshCodeStateQuietly()
                showInfo(L("Started recurring loop (%@). Use /loop stop to stop.", intervalLabel))
            } catch {
                showError(L("Couldn't start recurring loop. %@", error.localizedDescription))
            }
        }
    }

    /// Deletes a task. The threads its runs made stay, and go back to their project's list.
    public func deleteCodeSchedule(_ schedule: CodeSchedule) async {
        do {
            try await codeTransport(local: isLocalCodeSchedule(schedule.id)).deleteCodeSchedule(id: schedule.id)
            await refreshCodeStateQuietly()
            showInfo(L("Deleted schedule."))
        } catch {
            showError(L("Couldn't delete schedule. %@", error.localizedDescription))
        }
    }

    /// Runs a task now without moving its next run, then opens the thread the run went to.
    public func runCodeScheduleNow(_ schedule: CodeSchedule) async {
        do {
            let res = try await codeTransport(local: isLocalCodeSchedule(schedule.id)).runCodeSchedule(id: schedule.id)
            await refreshCodeStateQuietly()
            switch res.run.status {
            case "started":
                if let thread = codeThreads.first(where: { $0.id == res.run.threadId }) {
                    await selectCodeThread(thread)
                }
            case "skipped":
                showInfo(res.run.note ?? L("Skipped because the previous run is still in progress."))
            default:
                showError(L("Couldn't run. %@", res.run.note ?? ""))
            }
        } catch {
            showError(L("Couldn't run. %@", error.localizedDescription))
        }
    }

    /// Puts a thread away or brings it back into the list. Unifies legacy `settledAt` with `archivedAt`:
    /// restoring clears both so the thread returns to the active sidebar immediately.
    public func archiveCodeThread(id: String, archived: Bool) async {
        guard var thread = codeThreads.first(where: { $0.id == id }), thread.isEffectivelyArchived != archived else { return }
        let isLocal = isLocalCodeThread(id)
        let previous = thread
        thread.archivedAt = archived ? MorphPalette.isoString(from: Date()) : nil
        if !archived {
            thread.settledAt = nil
        }
        if archived {
            if stickyTriageThreadId == id {
                stickyTriageThreadId = nil
                stickyTriageStatus = nil
            }
            if keptUnreadThreadId == id {
                keptUnreadThreadId = nil
            }
        }
        applyThreadUpdateInMemory(thread, isLocal: isLocal)
        do {
            let updated = try await codeTransport(local: isLocal).archiveCodeThread(threadId: id, archived: archived)
            applyThreadUpdateInMemory(updated, isLocal: isLocal)
            if updated.isEffectivelyArchived != archived {
                // A server from before archiving keeps the thread as it was.
                showError(isLocal
                    ? L("morphcode on this Mac doesn't support archiving threads. Please update morphcode.")
                    : L("Server doesn't support archiving threads."))
                return
            }
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            #endif
        } catch {
            applyThreadUpdateInMemory(previous, isLocal: isLocal)
            showError(archived
                ? L("Failed to archive thread: %@", error.localizedDescription)
                : L("Failed to restore thread: %@", error.localizedDescription))
            return
        }
        // The open thread went to the archive: open the next active non-scheduled thread in its place.
        if archived, selectedCodeThreadId == id {
            if let next = listedCodeThreads.first(where: { !isCodeScheduleRun($0) && $0.isActiveForTriage() }) {
                await selectCodeThread(next)
            } else {
                saveCurrentCodeDraft()
                selectedCodeThreadId = nil
                restoreCurrentCodeDraft()
            }
        }
    }

    /// Renames a thread on its server with optimistic UI update and rollback on failure.
    public func renameCodeThread(id: String, title: String) async throws {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let isLocal = isLocalCodeThread(id)
        let previous = codeThreads.first(where: { $0.id == id })
        if let previous {
            applyThreadUpdateInMemory(previous.withOptimistic(title: clean), isLocal: isLocal)
        }
        do {
            let updated = try await codeTransport(local: isLocal).renameCodeThread(threadId: id, title: clean)
            applyThreadUpdateInMemory(updated, isLocal: isLocal)
        } catch {
            if let previous {
                applyThreadUpdateInMemory(previous, isLocal: isLocal)
            }
            throw error
        }
    }

    /// Snoozes a thread until the given ISO-8601 timestamp (or unsnoozes when `until` is nil), with optimistic UI.
    public func snoozeCodeThread(id: String, until: String?) async {
        guard var thread = codeThreads.first(where: { $0.id == id }) else { return }
        let isLocal = isLocalCodeThread(id)
        let previous = thread
        thread.snoozedUntil = until
        if until != nil, stickyTriageThreadId == id {
            stickyTriageThreadId = nil
            stickyTriageStatus = nil
        }
        applyThreadUpdateInMemory(thread, isLocal: isLocal)
        do {
            let updated = try await codeTransport(local: isLocal).snoozeCodeThread(threadId: id, until: until)
            applyThreadUpdateInMemory(updated, isLocal: isLocal)
            showInfo(until == nil ? L("Unsnoozed thread.") : L("Snoozed thread."))
        } catch {
            applyThreadUpdateInMemory(previous, isLocal: isLocal)
            showError(L("Couldn't update thread snooze. %@", error.localizedDescription))
            return
        }
        if until != nil, selectedCodeThreadId == id {
            if let next = listedCodeThreads.first(where: { !isCodeScheduleRun($0) && $0.isActiveForTriage() }) {
                await selectCodeThread(next)
            } else {
                selectedCodeThreadId = nil
            }
        }
    }

    /// Asks the server to regenerate a concise title for the thread.
    public func regenerateCodeThreadTitle(id: String) async {
        let isLocal = isLocalCodeThread(id)
        do {
            let updated = try await codeTransport(local: isLocal).regenerateCodeThreadTitle(threadId: id)
            applyThreadUpdateInMemory(updated, isLocal: isLocal)
            showInfo(L("Regenerated thread title."))
        } catch {
            showError(L("Couldn't regenerate title. %@", error.localizedDescription))
        }
    }

    /// Delegates a sub-task to a new child thread under `parentThreadId`.
    public func delegateCodeTask(
        parentThreadId: String,
        prompt: String,
        worktree: Bool = false,
        model: String? = nil,
        effort: String? = nil,
        accessMode: String? = nil
    ) async {
        let clean = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let isLocal = isLocalCodeThread(parentThreadId)
        do {
            let child = try await codeTransport(local: isLocal).delegateCodeTask(
                parentThreadId: parentThreadId,
                prompt: clean,
                worktree: worktree,
                model: model,
                effort: effort,
                accessMode: accessMode
            )
            applyThreadUpdateInMemory(child, isLocal: isLocal)
            showInfo(L("Started delegated task: %@", child.title))
            await selectCodeThread(child)
            attachRunningCodeThreads()
        } catch {
            showError(L("Couldn't start delegated task. %@", error.localizedDescription))
        }
    }

    /// Selects the next active thread needing attention in triage priority order (awaiting action → failed → completed).
    public func selectNextAttentionCodeThread() async {
        let now = Date()
        let attentionThreads = listedCodeThreads
            .filter { thread in
                !isCodeScheduleRun(thread)
                    && thread.isActiveForTriage(now: now)
                    && codeVisualStatus(of: thread).needsAttention
            }
            .sorted { a, b in
                let sa = codeVisualStatus(of: a)
                let sb = codeVisualStatus(of: b)
                if sa != sb { return sa < sb }
                return CodeThread.newestFirst(a, b)
            }
        guard !attentionThreads.isEmpty else {
            showInfo(L("No threads need attention."))
            return
        }
        if let currentId = selectedCodeThreadId,
           let idx = attentionThreads.firstIndex(where: { $0.id == currentId }) {
            let next = attentionThreads[(idx + 1) % attentionThreads.count]
            await selectCodeThread(next)
        } else if let first = attentionThreads.first {
            await selectCodeThread(first)
        }
    }

    /// Optimistically clears unread/archive/settle/snooze state when a new prompt is sent to an existing thread.
    func clearOptimisticCodeThreadTriageState(threadId: String) {
        if stickyTriageThreadId == threadId {
            stickyTriageThreadId = nil
            stickyTriageStatus = nil
        }
        if keptUnreadThreadId == threadId {
            keptUnreadThreadId = nil
        }
        pendingReadThreadIds.remove(threadId)
        guard var thread = codeThreads.first(where: { $0.id == threadId }) else { return }
        if thread.unreadCount > 0 || thread.archivedAt != nil || thread.settledAt != nil || thread.snoozedUntil != nil {
            thread.unreadCount = 0
            thread.archivedAt = nil
            thread.settledAt = nil
            thread.snoozedUntil = nil
            applyThreadUpdateInMemory(thread, isLocal: isLocalCodeThread(threadId))
        }
    }

    /// Marks a thread's finished turn as seen, or as not seen yet the way Mail marks a message unread. The open
    /// thread marked unread stays unread until the member opens another thread.
    public func setCodeThreadUnread(id: String, unread: Bool) async {
        guard var thread = codeThreads.first(where: { $0.id == id }) else { return }
        let isLocal = isLocalCodeThread(id)
        let previous = thread
        thread.unreadCount = unread ? max(thread.unreadCount, 1) : 0
        if stickyTriageThreadId == id {
            stickyTriageThreadId = nil
            stickyTriageStatus = nil
        }
        if unread {
            pendingReadThreadIds.remove(id)
        } else {
            pendingReadThreadIds.insert(id)
        }
        applyThreadUpdateInMemory(thread, isLocal: isLocal)
        keptUnreadThreadId = unread ? id : nil
        defer {
            if !unread {
                pendingReadThreadIds.remove(id)
            }
        }
        do {
            let transport = try await codeTransport(local: isLocal)
            if unread {
                applyThreadUpdateInMemory(try await transport.markCodeThreadUnread(threadId: id), isLocal: isLocal)
            } else {
                try await transport.markCodeThreadRead(threadId: id)
            }
        } catch {
            applyThreadUpdateInMemory(previous, isLocal: isLocal)
            showError(L("Couldn't update read status. %@", error.localizedDescription))
        }
    }

    /// Adds images to the composer once each is read and made into a PNG, JPEG, GIF or WebP every engine takes
    /// (`CodeImageNormalizer`). They are read off the main thread, in the order given, with a placeholder tile each
    /// meanwhile. One that cannot be read is named in an error and the rest still attach.

    /// ISO-8601 timestamp 1 hour from now for Snooze.
    public static func snoozeOneHourISO() -> String {
        MorphPalette.isoString(from: Date().addingTimeInterval(3600))
    }

    /// ISO-8601 timestamp for tomorrow 09:00 local time for Snooze.
    public static func snoozeTomorrowMorningISO() -> String {
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(86400)
        let morning = cal.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow
        return MorphPalette.isoString(from: morning)
    }
}

extension CodeThread {
    /// Creates an optimistic local copy with updated `title` and/or `queue` without mutating server-owned fields.
    func withOptimistic(title newTitle: String? = nil, queue newQueue: [CodeQueuedPrompt]?? = nil) -> CodeThread {
        CodeThread(
            id: id,
            projectId: projectId,
            memberId: memberId,
            title: newTitle ?? title,
            model: model,
            provider: provider,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort,
            branch: branch,
            baseBranch: baseBranch,
            worktreePath: worktreePath,
            status: status,
            pinned: pinned,
            routedAccountId: routedAccountId,
            routedAccountLabel: routedAccountLabel,
            usage: usage,
            scheduleId: scheduleId,
            unreadCount: unreadCount,
            queue: newQueue ?? queue,
            archivedAt: archivedAt,
            createdAt: createdAt,
            updatedAt: updatedAt,
            settledAt: settledAt,
            snoozedUntil: snoozedUntil,
            parentThreadId: parentThreadId,
            linkedPRs: linkedPRs,
            linkedIssues: linkedIssues
        )
    }
}

extension MorphCodeStateSnapshot {
    /// Returns a copy with an approval removed (for optimistic approval decisions).
    func removingApproval(_ approvalId: String) -> MorphCodeStateSnapshot {
        MorphCodeStateSnapshot(
            memberId: memberId,
            memberOsUser: memberOsUser,
            hostRuntime: hostRuntime,
            daemonVersion: daemonVersion,
            projects: projects,
            threads: threads,
            approvals: approvals.filter { $0.id != approvalId },
            questions: questions,
            approvalRules: approvalRules,
            artifacts: artifacts,
            plugins: plugins,
            accounts: accounts,
            availableModels: availableModels,
            schedules: schedules
        )
    }

    func restoringApproval(_ approval: CodeApproval) -> MorphCodeStateSnapshot {
        guard !approvals.contains(where: { $0.id == approval.id }) else { return self }
        return MorphCodeStateSnapshot(
            memberId: memberId,
            memberOsUser: memberOsUser,
            hostRuntime: hostRuntime,
            daemonVersion: daemonVersion,
            projects: projects,
            threads: threads,
            approvals: approvals + [approval],
            questions: questions,
            approvalRules: approvalRules,
            artifacts: artifacts,
            plugins: plugins,
            accounts: accounts,
            availableModels: availableModels,
            schedules: schedules
        )
    }

    func removingQuestion(_ questionId: String) -> MorphCodeStateSnapshot {
        MorphCodeStateSnapshot(
            memberId: memberId,
            memberOsUser: memberOsUser,
            hostRuntime: hostRuntime,
            daemonVersion: daemonVersion,
            projects: projects,
            threads: threads,
            approvals: approvals,
            questions: questions?.filter { $0.id != questionId },
            approvalRules: approvalRules,
            artifacts: artifacts,
            plugins: plugins,
            accounts: accounts,
            availableModels: availableModels,
            schedules: schedules
        )
    }
}
