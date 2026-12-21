import Foundation
import Observation
import os
import MorphCore
import AppKit
import SystemConfiguration

extension MorphAppState {
    // MARK: - Morph Code Workspace & Team Login

    /// Stores a value only when it differs. The `@Observable` macro of Swift 6.1, which builds the shipped app,
    /// redraws every view that read a property on each assignment, an equal value included.
    @discardableResult
    func assignIfChanged<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<MorphAppState, Value>, _ value: Value) -> Bool {
        if self[keyPath: keyPath] != value {
            self[keyPath: keyPath] = value
            return true
        }
        return false
    }

    /// Flushes queued asynchronous SQLite writes synchronously (tests and shutdown helpers).
    public func flushLocalStoreAsyncWrites() {
        store.flushAsyncWrites()
    }

    /// Asynchronously flushes queued SQLite writes off the main actor so background/exit transitions never hit the iOS watchdog.
    public func flushLocalStoreAsyncWritesAsync() async {
        await store.flushAsyncWritesAsync()
    }

    // MARK: - Optimistic Overlay & Rollback Helpers

    func beginPendingRead(id: String) -> UInt64 {
        if var overlay = pendingThreadFieldOverlays[id] {
            overlay.unread = .unchanged
            if overlay.inFlightCount == 0 && !overlay.hasAnyField {
                pendingThreadFieldOverlays.removeValue(forKey: id)
            } else {
                pendingThreadFieldOverlays[id] = overlay
            }
        }
        let epoch = pendingReadEpoch[id, default: 0]
        pendingReadThreadCounts[id, default: 0] += 1
        return epoch
    }

    func endPendingRead(
        id: String,
        epoch: UInt64,
        succeeded: Bool,
        isLocal: Bool
    ) {
        guard pendingReadEpoch[id, default: 0] == epoch else {
            return
        }
        let remaining = (pendingReadThreadCounts[id] ?? 1) - 1
        if remaining <= 0 {
            pendingReadThreadCounts.removeValue(forKey: id)
        } else {
            pendingReadThreadCounts[id] = remaining
        }
        if succeeded && keptUnreadThreadId != id {
            codeWorkspaceSnapshotSeq &+= 1
            pendingReadCompletedAt[id] = (seq: codeWorkspaceSnapshotSeq, date: Date())
        }
    }

    func clearPendingRead(id: String) {
        pendingReadEpoch[id, default: 0] &+= 1
        pendingReadThreadCounts.removeValue(forKey: id)
        pendingReadCompletedAt.removeValue(forKey: id)
    }

    func isPendingReadThread(_ id: String, isLocal: Bool) -> Bool {
        if (pendingReadThreadCounts[id] ?? 0) > 0 { return true }
        if let completed = pendingReadCompletedAt[id] {
            return lastAppliedLocalSnapshotStartSeq < completed.seq
        }
        return false
    }

    func beginPendingReviewDismiss(id: String) -> UInt64 {
        let epoch = pendingReviewDismissEpoch[id, default: 0]
        pendingReviewDismissThreadCounts[id, default: 0] += 1
        return epoch
    }

    func endPendingReviewDismiss(
        id: String,
        epoch: UInt64,
        succeeded: Bool,
        isLocal: Bool
    ) {
        guard pendingReviewDismissEpoch[id, default: 0] == epoch else {
            return
        }
        let remaining = (pendingReviewDismissThreadCounts[id] ?? 1) - 1
        if remaining <= 0 {
            pendingReviewDismissThreadCounts.removeValue(forKey: id)
        } else {
            pendingReviewDismissThreadCounts[id] = remaining
        }
        if succeeded {
            codeWorkspaceSnapshotSeq &+= 1
            pendingReviewDismissCompletedAt[id] = (seq: codeWorkspaceSnapshotSeq, date: Date())
        }
    }

    func isPendingReviewDismissThread(_ id: String, isLocal: Bool) -> Bool {
        if (pendingReviewDismissThreadCounts[id] ?? 0) > 0 { return true }
        if let completed = pendingReviewDismissCompletedAt[id] {
            return lastAppliedLocalSnapshotStartSeq < completed.seq
        }
        return false
    }

    func beginThreadFieldOverlay(
        id: String,
        isLocal: Bool,
        configure: (inout CodeThreadPendingOverlay, UInt64) -> Void
    ) -> UInt64 {
        pendingThreadOverlayRev &+= 1
        let rev = pendingThreadOverlayRev
        var overlay = pendingThreadFieldOverlays[id] ?? CodeThreadPendingOverlay()
        overlay.inFlightCount += 1
        overlay.isLocal = isLocal
        overlay.completedAt = nil
        configure(&overlay, rev)
        pendingThreadFieldOverlays[id] = overlay
        return rev
    }

    func completeThreadFieldOverlay(
        id: String,
        rev: UInt64,
        isLocal: Bool,
        succeeded: Bool
    ) {
        guard var overlay = pendingThreadFieldOverlays[id] else {
            return
        }
        overlay.inFlightCount = max(0, overlay.inFlightCount - 1)
        if succeeded {
            codeWorkspaceSnapshotSeq &+= 1
            overlay.minSnapshotSeq = max(overlay.minSnapshotSeq, codeWorkspaceSnapshotSeq)
            if overlay.inFlightCount == 0 {
                overlay.completedAt = Date()
            }
            pendingThreadFieldOverlays[id] = overlay
        } else {
            overlay.clearFields(matching: rev)
            if overlay.inFlightCount == 0 && !overlay.hasAnyField {
                pendingThreadFieldOverlays.removeValue(forKey: id)
            } else {
                if overlay.inFlightCount == 0 && overlay.completedAt == nil {
                    overlay.completedAt = Date()
                }
                pendingThreadFieldOverlays[id] = overlay
            }
        }
    }

    func beginPendingApprovalDecision(id: String) {
        pendingDecidedApprovalInFlightIds.insert(id)
        pendingDecidedApprovalIds.insert(id)
        pendingDecidedApprovalCompletedAt.removeValue(forKey: id)
    }

    func completePendingApprovalDecision(
        id: String,
        isLocal: Bool,
        succeeded: Bool
    ) {
        pendingDecidedApprovalInFlightIds.remove(id)
        if succeeded {
            codeWorkspaceSnapshotSeq &+= 1
            pendingDecidedApprovalCompletedAt[id] = (isLocal: isLocal, seq: codeWorkspaceSnapshotSeq, date: Date())
        } else {
            pendingDecidedApprovalIds.remove(id)
            pendingDecidedApprovalCompletedAt.removeValue(forKey: id)
        }
    }

    func hasActiveCodeOverlays(isLocal: Bool) -> Bool {
        if !pendingDeletedCodeThreadIds.isEmpty { return true }
        if pendingThreadFieldOverlays.values.contains(where: { $0.isLocal == isLocal }) { return true }
        if !pendingReadThreadCounts.isEmpty || !pendingReadCompletedAt.isEmpty { return true }
        if !pendingReviewDismissThreadCounts.isEmpty || !pendingReviewDismissCompletedAt.isEmpty { return true }
        return false
    }

    /// Returns a copy of `snapshot` with still-active optimistic mutations applied so stale pre-mutation
    /// snapshots never overwrite `localCodeState` or poison RAM/SQLite caches.
    func snapshotPreservingActiveCodeOverlays(_ snapshot: MorphCodeStateSnapshot, isLocal: Bool) -> MorphCodeStateSnapshot {
        guard hasActiveCodeOverlays(isLocal: isLocal) else {
            return snapshot
        }
        let appliedSeq = lastAppliedLocalSnapshotStartSeq
        var changed = false
        var adjusted: [CodeThread] = []
        adjusted.reserveCapacity(snapshot.threads.count)
        for raw in snapshot.threads {
            if pendingDeletedCodeThreadIds.contains(raw.id) {
                changed = true
                continue
            }
            var t = raw
            if isPendingReadThread(t.id, isLocal: isLocal) && t.unreadCount > 0 {
                t.unreadCount = 0
                changed = true
            }
            if isPendingReviewDismissThread(t.id, isLocal: isLocal) && t.isNeedsReview {
                t.reviewRequestedAt = nil
                t.reviewReason = nil
                t.reviewScheduleId = nil
                t.reviewRunId = nil
                changed = true
            }
            if let overlay = pendingThreadFieldOverlays[t.id],
               overlay.isLocal == isLocal,
               overlay.inFlightCount > 0 || appliedSeq < overlay.minSnapshotSeq {
                let before = t
                overlay.apply(to: &t)
                if t != before {
                    changed = true
                }
            }
            adjusted.append(t)
        }
        return changed ? snapshot.replacingThreads(adjusted) : snapshot
    }

    @discardableResult
    func pruneCompletedCodeOverlays(
        isLocal: Bool,
        snapshotStartSeq: UInt64?,
        incomingSnapshot: MorphCodeStateSnapshot
    ) -> (removedAny: Bool, needsVerificationRefresh: Bool) {
        var removedAny = false
        var needsVerificationRefresh = false
        let now = Date()
        if let snapshotStartSeq {
            lastAppliedLocalSnapshotStartSeq = max(lastAppliedLocalSnapshotStartSeq, snapshotStartSeq)
        }
        let appliedSeq = lastAppliedLocalSnapshotStartSeq
        let threadById = Dictionary(incomingSnapshot.threads.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let approvalIds = Set(incomingSnapshot.approvals.map(\.id))

        for (id, entry) in Array(pendingReadCompletedAt) where (pendingReadThreadCounts[id] ?? 0) == 0 {
            if let thread = threadById[id] {
                if (snapshotStartSeq != nil && appliedSeq >= entry.seq)
                    || thread.unreadCount == 0
                    || (snapshotStartSeq == nil && now.timeIntervalSince(entry.date) >= 2.0) {
                    pendingReadCompletedAt.removeValue(forKey: id)
                    removedAny = true
                }
            } else if now.timeIntervalSince(entry.date) >= 30.0 {
                pendingReadCompletedAt.removeValue(forKey: id)
                removedAny = true
            }
        }

        for (id, entry) in Array(pendingReviewDismissCompletedAt) where (pendingReviewDismissThreadCounts[id] ?? 0) == 0 {
            if let thread = threadById[id] {
                if (snapshotStartSeq != nil && appliedSeq >= entry.seq)
                    || !thread.isNeedsReview
                    || (snapshotStartSeq == nil && now.timeIntervalSince(entry.date) >= 2.0) {
                    pendingReviewDismissCompletedAt.removeValue(forKey: id)
                    removedAny = true
                }
            } else if now.timeIntervalSince(entry.date) >= 30.0 {
                pendingReviewDismissCompletedAt.removeValue(forKey: id)
                removedAny = true
            }
        }

        for (id, overlay) in Array(pendingThreadFieldOverlays) where overlay.isLocal == isLocal && overlay.inFlightCount == 0 {
            let thread = threadById[id]
            let matches = thread.map { overlay.matchesSnapshot($0) } == true
            let expiredPush = snapshotStartSeq == nil && overlay.completedAt.map { now.timeIntervalSince($0) >= 2.0 } == true
            if (snapshotStartSeq != nil && appliedSeq >= overlay.minSnapshotSeq)
                || thread == nil
                || matches
                || expiredPush {
                if expiredPush && thread != nil && !matches {
                    needsVerificationRefresh = true
                }
                pendingThreadFieldOverlays.removeValue(forKey: id)
                removedAny = true
            }
        }

        for (id, entry) in Array(pendingDeletedCompletedAt) where entry.isLocal == isLocal && !pendingDeletedInFlightIds.contains(id) {
            let decision = CodeDeletedThreadTombstonePolicy.evaluate(
                isInFlight: false,
                isAbsentFromSnapshot: threadById[id] == nil,
                isAuthoritativeAfterDelete: snapshotStartSeq != nil && appliedSeq >= entry.seq,
                isPushSnapshot: snapshotStartSeq == nil,
                elapsedSinceCompleted: now.timeIntervalSince(entry.date)
            )
            if decision.shouldRemoveTombstone {
                pendingDeletedCompletedAt.removeValue(forKey: id)
                pendingDeletedCodeThreadIds.remove(id)
                removedAny = true
                if decision.needsVerificationRefresh {
                    needsVerificationRefresh = true
                }
            }
        }

        for (id, entry) in Array(pendingDecidedApprovalCompletedAt) where entry.isLocal == isLocal && !pendingDecidedApprovalInFlightIds.contains(id) {
            if (snapshotStartSeq != nil && appliedSeq >= entry.seq)
                || !approvalIds.contains(id)
                || (snapshotStartSeq == nil && now.timeIntervalSince(entry.date) >= 2.0) {
                pendingDecidedApprovalCompletedAt.removeValue(forKey: id)
                pendingDecidedApprovalIds.remove(id)
                removedAny = true
            }
        }

        return (removedAny, needsVerificationRefresh)
    }

    /// Recomputes merged/sorted Morph Code projections once per snapshot update so SwiftUI rows read O(1) arrays & sets.
    /// Each projection is stored only when it changed, so a snapshot that differs in a thread's usage alone redraws the
    /// context meter and nothing else.
    func rebuildCodeCaches() {
        let localProjects = localCodeState?.projects ?? []
        let localThreads = localCodeState?.threads ?? []
        let localSchedules = localCodeState?.schedules ?? []

        assignIfChanged(\.localProjectIds, Set(localProjects.map(\.id)))
        suppressLocalThreadIdsDidSet = true
        assignIfChanged(\.localThreadIds, Set(localThreads.map(\.id)))
        suppressLocalThreadIdsDidSet = false
        assignIfChanged(\.localScheduleIds, Set(localSchedules.map(\.id)))
        assignIfChanged(\.localCodeDaemonVersion, localCodeState?.daemonVersion)

        var seenProjects = Set<String>(minimumCapacity: localProjects.count)
        var mergedProjects: [CodeProject] = []
        mergedProjects.reserveCapacity(localProjects.count)
        for p in localProjects where seenProjects.insert(p.id).inserted { mergedProjects.append(p) }
        if assignIfChanged(\.codeProjects, mergedProjects) {
            codeProjectsVersion &+= 1
        }

        var listed: [String: String] = [:]
        for project in mergedProjects where !project.isConversations {
            listed[project.id] = project.id
        }
        if assignIfChanged(\.codeListedProjectIds, listed) {
            codeProjectsVersion &+= 1
        }
        updateCodeFolderProjectsList()

        var seenThreads = Set<String>(minimumCapacity: localThreads.count)
        var mergedThreads: [CodeThread] = []
        var usageByThread: [String: CodeTokenUsage] = [:]
        mergedThreads.reserveCapacity(localThreads.count)
        for raw in localThreads {
            guard !pendingDeletedCodeThreadIds.contains(raw.id),
                  seenThreads.insert(raw.id).inserted else { continue }
            var t = raw
            if isPendingReadThread(t.id, isLocal: true) && t.unreadCount > 0 {
                t.unreadCount = 0
            }
            if isPendingReviewDismissThread(t.id, isLocal: true) && t.isNeedsReview {
                t.reviewRequestedAt = nil
                t.reviewReason = nil
                t.reviewScheduleId = nil
                t.reviewRunId = nil
            }
            if let overlay = pendingThreadFieldOverlays[t.id] {
                if overlay.inFlightCount > 0 || lastAppliedLocalSnapshotStartSeq < overlay.minSnapshotSeq {
                    overlay.apply(to: &t)
                }
            }
            if codeLiveRuns[t.id] != nil {
                usageByThread[t.id] = codeThreadUsage[t.id] ?? t.usage
            } else {
                usageByThread[t.id] = t.usage ?? codeThreadUsage[t.id]
            }
            t.usage = nil
            mergedThreads.append(t)
        }
        mergedThreads.sort(by: CodeThread.newestFirst)
        var threadsById: [String: CodeThread] = [:]
        threadsById.reserveCapacity(mergedThreads.count)
        for t in mergedThreads {
            threadsById[t.id] = t
        }
        codeThreadsById = threadsById
        suppressCodeThreadsDidSet = true
        if assignIfChanged(\.codeThreads, mergedThreads) {
            codeThreadsVersion &+= 1
        }
        suppressCodeThreadsDidSet = false
        suppressCodeThreadUsageDidSet = true
        assignIfChanged(\.codeThreadUsage, usageByThread)
        suppressCodeThreadUsageDidSet = false

        var seenSchedules = Set<String>(minimumCapacity: localSchedules.count)
        var mergedSchedules: [CodeSchedule] = []
        for s in localSchedules where seenSchedules.insert(s.id).inserted { mergedSchedules.append(s) }
        mergedSchedules.sort { a, b in
            if a.enabled != b.enabled { return a.enabled }
            return (a.nextRunAt ?? a.createdAt) < (b.nextRunAt ?? b.createdAt)
        }
        if assignIfChanged(\.codeSchedules, mergedSchedules) {
            codeSchedulesVersion &+= 1
        }
        let activeScheduleIds = Set(mergedSchedules.lazy.filter { $0.enabled && !($0.nextRunAt ?? "").isEmpty }.map(\.id))
        assignIfChanged(\.activeCodeScheduleIds, activeScheduleIds)

        let now = Date()
        let hiddenProjectIds = Set(mergedProjects.lazy.filter(\.isConversations).map(\.id))
        var sideChats: [String: [CodeThread]] = [:]
        var mainThreads: [CodeThread] = []
        mainThreads.reserveCapacity(mergedThreads.count)
        for thread in mergedThreads {
            if thread.isSubagent {
                if codeSubagentThreadsById[thread.id] != thread {
                    codeSubagentThreadsById[thread.id] = thread
                }
                syncSubagentTabMeta(forSubagentThread: thread)
            } else if thread.isSideChat {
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
        let snoozed = listedCodeThreads
            .filter { $0.isSnoozed(now: now, activeScheduleIds: activeScheduleIds) }
            .sorted { a, b in
                let wa = a.snoozedUntilDate ?? .distantFuture
                let wb = b.snoozedUntilDate ?? .distantFuture
                return wa == wb ? a.id < b.id : wa < wb
            }
        assignIfChanged(\.snoozedCodeThreads, snoozed)
        let snoozedIdSet = Set(snoozed.map(\.id))

        var seenApprovals = Set<String>()
        var mergedApprovals: [CodeApproval] = []
        var byThread: [String: [CodeApproval]] = [:]
        var pendingByThread: [String: Int] = [:]
        for a in (localCodeState?.approvals ?? [])
            where !pendingDecidedApprovalIds.contains(a.id)
                && !pendingDeletedCodeThreadIds.contains(a.threadId)
                && seenApprovals.insert(a.id).inserted {
            mergedApprovals.append(a)
            byThread[a.threadId, default: []].append(a)
            if a.status == "pending" { pendingByThread[a.threadId, default: 0] += 1 }
        }
        for (hydratedThreadId, threadApprovals) in hydratedCodeApprovalsByThread
            where !pendingDeletedCodeThreadIds.contains(hydratedThreadId) {
            for a in threadApprovals
                where !pendingDecidedApprovalIds.contains(a.id)
                    && seenApprovals.insert(a.id).inserted {
                mergedApprovals.append(a)
                byThread[a.threadId, default: []].append(a)
                if a.status == "pending" { pendingByThread[a.threadId, default: 0] += 1 }
            }
        }
        assignIfChanged(\.codeApprovals, mergedApprovals)
        assignIfChanged(\.codeApprovalsByThread, byThread)
        assignIfChanged(\.pendingCodeApprovalCountByThread, pendingByThread)

        var seenQuestions = Set<String>()
        var questionsByThread: [String: [CodeUserQuestion]] = [:]
        for q in (localCodeState?.questions ?? []) where q.status == "pending" && seenQuestions.insert(q.id).inserted {
            questionsByThread[q.threadId, default: []].append(q)
        }
        suppressPendingCodeQuestionsDidSet = true
        assignIfChanged(\.pendingCodeQuestionsByThread, questionsByThread)
        suppressPendingCodeQuestionsDidSet = false

        let rawVisualStatus: (CodeThread) -> CodeThreadVisualStatus = { thread in
            let run = self.codeLiveRuns[thread.id]
            let signals = CodeThreadSignals(
                isRunning: run != nil,
                hasPendingApproval: run?.approval != nil || (pendingByThread[thread.id] ?? 0) > 0,
                hasPendingQuestion: run?.question != nil || !(questionsByThread[thread.id] ?? []).isEmpty
            )
            return thread.visualStatus(signals: signals)
        }
        assignIfChanged(\.reviewCodeThreads, listedCodeThreads
            .filter { $0.isNeedsReview && !snoozedIdSet.contains($0.id) }
            .sorted { a, b in
                let sa = rawVisualStatus(a)
                let sb = rawVisualStatus(b)
                if sa != sb { return sa < sb }
                let ra = a.reviewRequestedAt ?? a.updatedAt
                let rb = b.reviewRequestedAt ?? b.updatedAt
                return ra == rb ? a.id > b.id : ra > rb
            })

        if let stickyId = stickyTriageThreadId {
            let stillValid = selectedCodeThreadId == stickyId
                && codeLiveRuns[stickyId] == nil
                && listedCodeThreads.contains(where: { $0.id == stickyId && $0.isActiveForTriage(now: now, activeScheduleIds: activeScheduleIds) && $0.status != "running" })
            if !stillValid {
                stickyTriageThreadId = nil
                stickyTriageStatus = nil
            }
        }
        scheduleNextSnoozeWakeup(now: now)

        var seenArtifacts = Set<String>()
        var mergedArtifacts: [CodeArtifact] = []
        for a in (localCodeState?.artifacts ?? []) where seenArtifacts.insert(a.id).inserted { mergedArtifacts.append(a) }
        for (hydratedThreadId, threadArtifacts) in hydratedCodeArtifactsByThread
            where !pendingDeletedCodeThreadIds.contains(hydratedThreadId) {
            for a in threadArtifacts where seenArtifacts.insert(a.id).inserted {
                mergedArtifacts.append(a)
            }
        }
        assignIfChanged(\.codeArtifacts, mergedArtifacts)

        let localAccounts = localCodeState?.accounts ?? []
        assignIfChanged(\.codeAccounts, localAccounts)

        let localModels = localCodeState?.availableModels ?? []
        assignIfChanged(\.cachedLocalCodeModels, Self.mergedCodeModels(primary: localModels, secondary: []))

        rebuildCodeCatalogIndex(now: now)
        syncMountedCodeThreadBoxes(
            threadsById: threadsById,
            approvalsByThread: byThread,
            usageByThread: usageByThread,
            questionsByThread: questionsByThread,
            snoozedIds: snoozedIdSet
        )
    }

    /// Rebuilds the immutable `CodeCatalogIndex` snapshot used for O(1) lookups, attention badges,
    /// sidebar navigation order, and instant in-memory search.
    /// Dirty-gated on catalog inputs so usage-only or unrelated snapshot ticks skip reconstruction completely,
    /// and equality-guarded before publishing to SwiftUI.
    func rebuildCodeCatalogIndex(now: Date = Date()) {
        var approvalCounts = pendingCodeApprovalCountByThread
        for (tid, run) in codeLiveRuns where run.approval != nil {
            approvalCounts[tid] = max(approvalCounts[tid] ?? 0, 1)
        }
        var questionCounts: [String: Int] = [:]
        questionCounts.reserveCapacity(pendingCodeQuestionsByThread.count)
        for (tid, qs) in pendingCodeQuestionsByThread where !qs.isEmpty {
            questionCounts[tid] = qs.count
        }
        for (tid, run) in codeLiveRuns where run.question != nil {
            questionCounts[tid] = max(questionCounts[tid] ?? 0, 1)
        }
        let liveRunIds = Set(codeLiveRuns.keys)
        let signature = CodeCatalogInputSignature(
            threadsVersion: codeThreadsVersion,
            projectsVersion: codeProjectsVersion,
            schedulesVersion: codeSchedulesVersion,
            groupsVersion: codeThreadGroupsVersion,
            approvalCounts: approvalCounts,
            questionCounts: questionCounts,
            liveRunIds: liveRunIds,
            stickyThreadId: stickyTriageThreadId,
            stickyStatus: stickyTriageStatus,
            snoozeClockTick: snoozeClockTick
        )
        guard lastCodeCatalogSignature != signature else {
            return
        }

        var orderedProjects: [CodeProject] = []
        orderedProjects.reserveCapacity(codeProjects.count)
        var seenProj = Set<String>(minimumCapacity: codeProjects.count)
        for p in codeFolderProjects where seenProj.insert(p.id).inserted {
            orderedProjects.append(p)
        }
        for p in codeProjects where seenProj.insert(p.id).inserted {
            orderedProjects.append(p)
        }
        let nextIndex = CodeCatalogIndex(
            threads: codeThreads,
            projects: orderedProjects,
            schedules: codeSchedules,
            threadGroups: codeThreadGroups,
            approvalsByThread: approvalCounts,
            questionsByThread: questionCounts,
            liveRunThreadIds: liveRunIds,
            listedUnder: codeListedProjectIds,
            stickyThreadId: stickyTriageThreadId,
            stickyStatus: stickyTriageStatus,
            now: now,
            alreadySorted: true
        )
        lastCodeCatalogSignature = signature
        assignIfChanged(\.codeCatalogIndex, nextIndex)
        assignIfChanged(\.activeCodeScheduleIds, nextIndex.activeScheduleIds)
        assignIfChanged(\.codePendingApprovalCount, nextIndex.pendingApprovalCount)
        assignIfChanged(\.codeAttentionCount, nextIndex.attentionCount)
        assignIfChanged(\.codeHighestAttentionStatus, nextIndex.highestAttentionStatus)
        recomputeCodeNotifiedAttentionCount(now: now)
        recomputeCodeMenuBarMascotState()
    }

    /// Recomputes the scalar notified Code attention badge count from `codeCatalogIndex` without touching per-thread boxes.
    func recomputeCodeNotifiedAttentionCount(now: Date = Date()) {
        guard codeNotificationsEnabled else {
            assignIfChanged(\.codeNotifiedAttentionCount, 0)
            return
        }
        let prefs = PushNotificationPreferences(
            codeEnabled: codeNotificationsEnabled,
            codeTurnDone: codeNotifyTurnDone,
            codeTurnFailed: codeNotifyTurnFailed,
            codeAttention: codeNotifyAttention,
            codeSound: codeNotificationSoundEnabled,
            chatEnabled: false,
            chatSound: false,
            chatSources: []
        )
        let activeSchedules = activeCodeScheduleIds
        var count = 0
        for thread in listedCodeThreads {
            guard thread.isActiveForTriage(now: now, activeScheduleIds: activeSchedules) else { continue }
            let status = codeCatalogIndex.visualStatus(for: thread.id)
            let effective: CodeThreadVisualStatus?
            if status.needsAttention {
                effective = status
            } else if thread.isNeedsReview {
                effective = .completedUnread
            } else {
                effective = nil
            }
            if let effective, AppBadgeCountPolicy.countsCode(effective, preferences: prefs) {
                count += 1
            }
        }
        assignIfChanged(\.codeNotifiedAttentionCount, count)
    }

    /// Recomputes the scalar Code menu-bar mascot pose & active run count so menu-bar chrome never observes `codeLiveRuns`.
    func recomputeCodeMenuBarMascotState() {
        var liveStates: [MorphMascotState] = []
        liveStates.reserveCapacity(codeLiveRuns.count + (pendingDraftCodeRun == nil ? 0 : 1))
        for run in codeLiveRuns.values {
            liveStates.append(run.mascotState)
        }
        if let draftRun = pendingDraftCodeRun {
            liveStates.append(draftRun.mascotState)
        }
        let highestAttention = codeHighestAttentionStatus
        let effectiveCodeApprovals = max(
            codePendingApprovalCount,
            highestAttention == .awaitingAction ? 1 : 0
        )
        let summary = MorphMenuBarSummary.resolve(
            isOffline: false,
            codePendingApprovalCount: effectiveCodeApprovals,
            codeLiveStates: liveStates,
            hasUnreadFailedCode: highestAttention == .failed,
            hasUnreadCompletedCode: highestAttention == .completedUnread
        )
        assignIfChanged(\.codeMenuBarMascotState, summary.mascotState)
        assignIfChanged(\.codeLiveRunCount, liveStates.count)
    }

    /// Thread IDs currently visible in the main Morph Code window (selected thread + active inspector subagent/sidechat tab).
    var activeVisibleCodeRunThreadIds: Set<String> {
        var ids = Set<String>()
        if let selected = selectedCodeThreadId, !selected.isEmpty {
            ids.insert(selected)
        }
        if isCodeInspectorPresented, let activeTab = codeInspectorTabs.active {
            if let subId = activeTab.subagentThreadId, !subId.isEmpty {
                ids.insert(subId)
            }
            if let sideId = activeTab.sideChatId, !sideId.isEmpty {
                ids.insert(sideId)
            }
        }
        return ids
    }

    /// Updates `CodeLiveRun.setVisible(_:)` for every running thread so offscreen runs skip 30fps SwiftUI publishes.
    func syncCodeLiveRunVisibility() {
        guard !codeLiveRuns.isEmpty else { return }
        let visibleIds = activeVisibleCodeRunThreadIds
        for (tid, run) in codeLiveRuns {
            run.setVisible(visibleIds.contains(tid))
        }
    }

    /// Syncs ONLY already-mounted `CodeThreadBox` entries (O(mounted)) with equality guards so inactive warm panes
    /// never redraw when unrelated threads update.
    private func syncMountedCodeThreadBoxes(
        threadsById: [String: CodeThread],
        approvalsByThread: [String: [CodeApproval]],
        usageByThread: [String: CodeTokenUsage],
        questionsByThread: [String: [CodeUserQuestion]],
        snoozedIds: Set<String>
    ) {
        guard !codeThreadBoxes.isEmpty else { return }
        for (tid, box) in codeThreadBoxes {
            let nextThread = threadsById[tid] ?? codeSubagentThreadsById[tid]
            if box.thread != nextThread {
                box.thread = nextThread
            }
            let nextApprovals = approvalsByThread[tid] ?? []
            if box.approvals != nextApprovals {
                box.approvals = nextApprovals
            }
            let nextUsage = usageByThread[tid]
            if box.usage != nextUsage {
                box.usage = nextUsage
            }
            let nextQuestions = questionsByThread[tid] ?? []
            if box.pendingQuestions != nextQuestions {
                box.pendingQuestions = nextQuestions
            }
            if !box.isLocal {
                box.isLocal = true
            }
            let nextSnoozed = snoozedIds.contains(tid)
            if box.isSnoozed != nextSnoozed {
                box.isSnoozed = nextSnoozed
            }
            let nextOverview = computeHasCodeOverviewContent(for: tid)
            if box.hasOverviewContent != nextOverview {
                box.hasOverviewContent = nextOverview
            }
        }
    }

    /// Updates `codeLoadingMessageThreadIds` and only the target thread's `CodeThreadBox` & `CodeSubagentBox`.
    func setCodeThreadLoadingMessages(_ loading: Bool, for threadId: String) {
        if loading {
            if !codeLoadingMessageThreadIds.contains(threadId) {
                codeLoadingMessageThreadIds.insert(threadId)
            }
        } else if codeLoadingMessageThreadIds.contains(threadId) {
            codeLoadingMessageThreadIds.remove(threadId)
        }
        if let box = codeThreadBoxes[threadId], box.isLoadingMessages != loading {
            box.isLoadingMessages = loading
        }
        if let subBox = codeSubagentBoxes[threadId], subBox.isLoading != loading {
            subBox.isLoading = loading
        }
    }

    /// Updates `loadingOlderCodeThreadIds` and only the target thread's `CodeThreadBox`.
    func setCodeThreadLoadingOlder(_ loading: Bool, for threadId: String) {
        if loading {
            if !loadingOlderCodeThreadIds.contains(threadId) {
                loadingOlderCodeThreadIds.insert(threadId)
            }
        } else if loadingOlderCodeThreadIds.contains(threadId) {
            loadingOlderCodeThreadIds.remove(threadId)
        }
        if let box = codeThreadBoxes[threadId], box.isLoadingOlder != loading {
            box.isLoadingOlder = loading
        }
    }

    /// Updates O(1) `codeSubagentMetaByThreadId` from a subagent child `CodeThread` snapshot.
    func syncSubagentTabMeta(forSubagentThread thread: CodeThread) {
        guard thread.isSubagent else { return }
        let existing = codeSubagentMetaByThreadId[thread.id]
        let isRunning = thread.status == "running" || codeLiveRuns[thread.id] != nil
        let next = CodeSubagentTabMeta(
            parentThreadId: thread.parentThreadId ?? existing?.parentThreadId ?? "",
            subagentThreadId: thread.id,
            role: thread.subagentRole ?? existing?.role,
            model: thread.model.isEmpty ? existing?.model : thread.model,
            effort: thread.reasoningEffort ?? existing?.effort,
            status: thread.status,
            isRunning: isRunning,
            summary: existing?.summary
        )
        if existing != next {
            codeSubagentMetaByThreadId[thread.id] = next
        }
        if let box = codeThreadBoxes[thread.id], box.thread != thread {
            box.thread = thread
        }
    }

    /// Extracts subagent tool blocks from a parent turn and updates `codeSubagentMetaByThreadId` only when changed.
    func syncSubagentTabMeta(from blocks: [CodeTurnBlock], parentThreadId: String) {
        guard !blocks.isEmpty else { return }
        for block in blocks {
            let subId = block.subagentThreadId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let nonEmptySubId = (subId?.isEmpty == false) ? subId : nil
            let callId = (block.toolCallId?.isEmpty == false) ? block.toolCallId : nil
            let isSubagentBlock = nonEmptySubId != nil
                || block.subagentStatus != nil
                || block.subagentRole != nil
                || CodeStepKind(block: block) == .agent
            guard isSubagentBlock else { continue }
            let primaryKey = nonEmptySubId ?? callId ?? block.id
            guard !primaryKey.isEmpty else { continue }
            let existing = codeSubagentMetaByThreadId[primaryKey]
            let subThread = nonEmptySubId.flatMap { codeSubagentThreadsById[$0] }
            let status = block.subagentStatus ?? block.status ?? (block.isRunning ? "running" : "completed")
            let threadStatus = subThread?.status
            let isRunning = block.isRunning
                || status == "running"
                || threadStatus == "running"
                || (nonEmptySubId.map { codeLiveRuns[$0] != nil } ?? false)
            let blockModel = block.subagentModel?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedModel = (blockModel?.isEmpty == false ? blockModel : nil)
                ?? (subThread?.model.isEmpty == false ? subThread?.model : nil)
                ?? existing?.model
            let resolvedEffort = block.subagentEffort ?? subThread?.reasoningEffort ?? existing?.effort
            let next = CodeSubagentTabMeta(
                parentThreadId: parentThreadId,
                subagentThreadId: nonEmptySubId ?? primaryKey,
                role: block.subagentRole ?? block.title,
                model: resolvedModel,
                effort: resolvedEffort,
                status: status,
                isRunning: isRunning,
                summary: block.subagentSummary ?? block.content
            )
            if codeSubagentMetaByThreadId[primaryKey] != next {
                codeSubagentMetaByThreadId[primaryKey] = next
            }
            if let callId, callId != primaryKey, codeSubagentMetaByThreadId[callId] != next {
                codeSubagentMetaByThreadId[callId] = next
            }
        }
    }

    static var currentDisplayScale: CGFloat {
        NSScreen.main?.backingScaleFactor ?? 2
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

    /// Where the thread's turns run (always the local daemon in Morph Code).
    public func codeTarget(of thread: CodeThread) -> CodeExecutionTarget {
        .local
    }

    public func isLocalCodeSchedule(_ id: String) -> Bool {
        true
    }

    /// Runs background SQLite cache hygiene shortly after launch to prune legacy duplicates and compact dead pages.
    func scheduleCodeCacheMaintenanceIfNeeded() {
        codeCacheMaintenanceTask?.cancel()
        let store = self.store
        codeCacheMaintenanceTask = Task(priority: .utility) {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await Task.detached(priority: .utility) {
                _ = try? store.performCodeCacheMaintenance()
            }.value
        }
    }

    /// The display name shown everywhere the local execution target appears.
    public var localDeviceDisplayName: String {
        Self.systemMacDeviceName()
    }

    /// Execution target label using the Mac's device name instead of a generic "Local Mac".
    public func codeTargetLabel(_ target: CodeExecutionTarget) -> String {
        switch target {
        case .cloud: return target.label
        case .local: return localDeviceDisplayName
        }
    }

    /// Header and composer shelf label for an execution target.
    public func codeTargetShelfLabel(_ target: CodeExecutionTarget) -> String {
        switch target {
        case .cloud: return target.shelfLabel
        case .local: return localDeviceDisplayName
        }
    }

    /// New-thread mode label using the Mac's device name for `.local`.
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
        public private(set) var threadId: String? = nil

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
                let project = codeCatalogIndex.project(id: draft.projectId)
                return CodeHeaderInfo(
                    systemImage: draft.mode.systemImage,
                    isTargetIcon: true,
                    // Keep the draft and the server's untitled placeholder identical until the first request is named.
                    title: L("New Thread"),
                    contextPrefix: project?.name ?? "",
                    targetLabel: project != nil ? codeNewThreadModeLabel(draft.mode) : ""
                )
            }
            let thread = selectedCodeThread
            let projectName = codeCatalogIndex.projectName(for: thread?.projectId)
            let target = thread.map { codeTarget(of: $0) }
            let prefix = [projectName, thread?.branch]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            return CodeHeaderInfo(
                systemImage: target?.systemImage ?? "cloud",
                isTargetIcon: target != nil,
                title: thread?.title ?? "Morph Code",
                contextPrefix: prefix,
                targetLabel: target.map { codeTargetShelfLabel($0) } ?? "",
                threadId: thread?.id
            )
        }
    }

    /// Context tooltip for a Code thread header (`project · branch · target`).
    public func codeHeaderContext(for thread: CodeThread) -> String {
        let projectName = codeCatalogIndex.projectName(for: thread)
        let target = codeTarget(of: thread)
        return [projectName, thread.branch, codeTargetShelfLabel(target)]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    public var availableCodeModels: [CodeModelOption] {
        cachedLocalCodeModels
    }

    /// Thread-scoped model catalog that avoids observing `selectedCodeTarget` or `selectedCodeThreadId`, keeping
    /// warm background conversation panes completely isolated from thread switches.
    public func availableCodeModels(forThreadId threadId: String?) -> [CodeModelOption] {
        cachedLocalCodeModels
    }

    /// Routine schedules excluding internal one-shot `snooze_wakeup` tasks, used only to separate routine run threads from project lists.
    public var visibleRoutineCodeSchedules: [CodeSchedule] {
        codeSchedules.filter { !$0.isSnoozeWakeup }
    }

    /// Schedules listed under `예약됨`: all routine schedules plus active one-shot thread wakeup schedules.
    public var visibleCodeSchedules: [CodeSchedule] {
        codeSchedules.filter(\.isVisibleInScheduledList)
    }

    /// Count of enabled schedules currently listed under `예약됨`.
    public var activeVisibleCodeScheduleCount: Int {
        visibleCodeSchedules.filter(\.enabled).count
    }

    /// Opens or focuses the in-thread find bar. When invoked with a non-empty text selection, prefills the query
    /// and keeps the bar open even if it was already presented; when invoked without a selection while the find
    /// field already holds focus, toggles the bar closed.
    public func presentCodeThreadFind(selection: CodeThreadFindSelection? = nil) {
        if let selection, let normalized = CodeThreadFind.normalizeSelectionForFind(selection.text) {
            codeThreadFindPendingSelection = CodeThreadFindSelection(
                text: normalized,
                sourceMessageId: selection.sourceMessageId,
                sourceSegmentId: selection.sourceSegmentId,
                sourceUTF16Range: selection.sourceUTF16Range
            )
            codeThreadFindQuery = normalized
            isCodeThreadFindPresented = true
            codeThreadFindFocusSeq &+= 1
            return
        }
        if !isCodeThreadFindPresented {
            isCodeThreadFindPresented = true
            codeThreadFindFocusSeq &+= 1
        } else if isCodeThreadFindFieldFocused {
            isCodeThreadFindPresented = false
        } else {
            codeThreadFindFocusSeq &+= 1
        }
    }

    /// Moves the active in-thread find match forward (`delta: 1`) or backward (`delta: -1`), used by ⌘G / ⇧⌘G.
    public func stepCodeThreadFind(delta: Int) {
        guard isCodeThreadFindPresented, !CodeThreadFind.normalizeQuery(codeThreadFindQuery).isEmpty else { return }
        codeThreadFindStepDelta = delta
        codeThreadFindStepSeq &+= 1
    }

    /// Extra top padding for the floating window notice toast so it clears Morph Code's top overlay banner and find bar on macOS.
    public func codeTopBannerNoticeOffset(for thread: CodeThread?, includeFindBar: Bool) -> Double {
        let showsStateBanner = thread.map { $0.isEffectivelyArchived || isCodeThreadSnoozed($0) } ?? false
        let showsFindBar = includeFindBar && thread != nil && isCodeThreadFindPresented
        switch (showsStateBanner, showsFindBar) {
        case (true, true): return 90
        case (true, false): return 50
        case (false, true): return 44
        case (false, false): return 0
        }
    }

    /// Top notice offset for the main window's active Morph Code thread.
    public var codeTopBannerNoticeOffset: Double {
        guard appMode == .code, !isCodeScheduledOpen else { return 0 }
        return codeTopBannerNoticeOffset(for: selectedCodeThread, includeFindBar: true)
    }

    /// Looks up any schedule by ID across local and cloud workspaces.
    public func codeSchedule(id: String?) -> CodeSchedule? {
        guard let id, !id.isEmpty else { return nil }
        return codeCatalogIndex.schedule(id: id)
    }

    /// Earliest upcoming active schedule bound to `threadId` (for "Snooze until next scheduled run").
    public func nextActiveCodeSchedule(for threadId: String) -> CodeSchedule? {
        codeSchedules
            .filter { $0.enabled && $0.threadId == threadId && !($0.nextRunAt ?? "").isEmpty }
            .min { ($0.nextRunAt ?? "") < ($1.nextRunAt ?? "") }
    }

    /// Whether `thread` is currently snoozed, accounting for schedule-linked snoozes that wait for server execution.
    public func isCodeThreadSnoozed(_ thread: CodeThread, now: Date = Date()) -> Bool {
        thread.isSnoozed(now: now, activeScheduleIds: activeCodeScheduleIds)
    }

    /// Schedules a single lightweight wakeup at the earliest upcoming pure time-based snooze expiry so expired threads reappear automatically.
    private func scheduleNextSnoozeWakeup(now: Date) {
        snoozeWakeupTask?.cancel()
        snoozeWakeupTask = nil
        let earliest = listedCodeThreads.compactMap { thread -> Date? in
            guard !thread.isScheduleSnoozed, let date = thread.snoozedUntilDate, date > now else { return nil }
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

    /// Runtime signals used to compute a thread's unified visual triage status, isolated to the thread's `CodeThreadBox`.
    public func codeThreadSignals(for thread: CodeThread) -> CodeThreadSignals {
        let box = codeThreadBox(for: thread.id)
        let run = box.liveRun
        let hasApproval = run?.approval != nil || box.approvals.contains(where: { $0.status == "pending" })
        let hasQuestion = run?.question != nil || !box.pendingQuestions.isEmpty
        return CodeThreadSignals(
            isRunning: box.hasLiveRun,
            hasPendingApproval: hasApproval,
            hasPendingQuestion: hasQuestion
        )
    }

    /// Single source of truth for a Morph Code thread's visual triage status across sidebar, folder headers, and badges.
    public func codeVisualStatus(of thread: CodeThread) -> CodeThreadVisualStatus {
        thread.visualStatus(signals: codeThreadSignals(for: thread))
    }

    public var selectedCodeThread: CodeThread? {
        guard let id = selectedCodeThreadId else { return nil }
        return codeThreadBox(for: id).thread
    }

    /// Approvals waiting in listed threads; an archived thread's approvals do not count.
    public var pendingCodeApprovalCount: Int {
        codePendingApprovalCount
    }

    /// Drops the current in-memory Morph Code workspace state.
    func forgetCodeWorkspace() {
        for (tid, task) in codeStreamTasks {
            codeStreamTaskGeneration[tid, default: 0] &+= 1
            task.cancel()
        }
        codeStreamTasks = [:]
        codeStreamTaskGeneration = [:]
        codeLiveRuns = [:]
        codeLiveRunIsLocal = [:]
        pendingDraftCodeRun = nil
        localRefreshNeedsHydrateSelected = false
        localSQLitePrewarmTask?.cancel()
        localSQLitePrewarmTask = nil
        for task in codeTerminalStreamTasks.values {
            task.cancel()
        }
        codeTerminalStreamTasks = [:]
        codeTerminalSessions = [:]
        codeTerminalBoxes.removeAll()
        codeTerminalLastPreviewDetectAt.removeAll()
        codeTerminalScreens = [:]
        codeTerminalSplitKeyByPrimary = [:]
        resetCodeInspectorEphemeralContent()
        codeFileSearchTask?.cancel()
        codeFileSearchTask = nil
        codeFileSearchSeq &+= 1
        codeFileSearchResults = []
        codeGitPRsSearchTask?.cancel()
        codeGitPRsSearchTask = nil
        codeGitPRsSearchSeq.removeAll()
        for task in codeGitPRTasks.values { task.cancel() }
        codeGitPRTasks.removeAll()
        minorThreadUpdateFlushTask?.cancel()
        minorThreadUpdateFlushTask = nil
        pendingMinorLocalThreadUpdates.removeAll()
        inFlightCodeThreadGroupsRefreshTask?.cancel()
        inFlightCodeThreadGroupsRefreshTask = nil
        lastCodeThreadGroupsRefreshAt = nil
        lastLocalBridgePrefetchAt = nil
        lastSQLitePrewarmAt = nil
        codeFullTextSearchTask?.cancel()
        codeFullTextSearchTask = nil
        codeFullTextSearchSeq &+= 1
        codeSearchHits = []
        pendingReadThreadCounts.removeAll()
        pendingReadCompletedAt.removeAll()
        pendingReadEpoch.removeAll()
        pendingReviewDismissThreadCounts.removeAll()
        pendingReviewDismissCompletedAt.removeAll()
        pendingReviewDismissEpoch.removeAll()
        pendingDeletedCodeThreadIds.removeAll()
        pendingDeletedInFlightIds.removeAll()
        pendingArchiveInFlightIds.removeAll()
        pendingDeletedCompletedAt.removeAll()
        pendingThreadFieldOverlays.removeAll()
        pendingDecidedApprovalIds.removeAll()
        pendingDecidedApprovalInFlightIds.removeAll()
        pendingDecidedApprovalCompletedAt.removeAll()
        localCodeState = nil
        keptUnreadThreadId = nil
        stickyTriageThreadId = nil
        stickyTriageStatus = nil
        inlineReviewScheduledThreadId = nil
        snoozeWakeupTask?.cancel()
        snoozeWakeupTask = nil
        forgetCodeUndo()
        pendingCodeQuestionsByThread = [:]
        snoozedCodeThreads = []
        reviewCodeThreads = []
        prewarmedCodeMessagesByThread = [:]
        prewarmedCodeMessageAccessOrder = []
        prewarmedCodeMessageBytesByThread = [:]
        codeMessageAccessOrder = []
        codeMessageBytesByThread = [:]
        codeMessagesByThread = [:]
        hydratedCodeArtifactsByThread = [:]
        hydratedCodeApprovalsByThread = [:]
        codeMessageLoadSeq = [:]
        codeMessageAppliedSeq = [:]
        codeMessageMutationSeq = [:]
        codeThreadHasMoreByThread = [:]
        codeThreadTotalCountByThread = [:]
        codeThreadOmittedOlderCountByThread = [:]
        loadingOlderCodeThreadIds = []
        codeDraftsByKey = [:]
        codeComposerText = ""
        codeComposerAttachments = []
        codeComposerQuotes = []
        codeComposerReferences = []
        codeComposerVoiceDictated = false
        codeDraftRevisionByThread = [:]
        codeSwarmsByThreadId = [:]
        codeSwarmLoadSeq = [:]
        clearCodeFileCache()
        codeGitStatusByProject = [:]
        codeGitStatusByThread = [:]
        codeGitFileDiffs = [:]
        codeGitStatusBySibling = [:]
        codeGitDiffGeneration = [:]
        codeGitFileDiffFailures = []
        codeGitFileDiffRequests = [:]
        codeGitPendingMutations = [:]
        codeGitBranchDiffs = [:]
        codeGitPRByProject = [:]
        codeGitPRByThread = [:]
        codeGitPRDetailsByProject = [:]
        codeGitPRsByProject = [:]
        codeWorkflows = []
        codeWorkflowRuns = []
        selectedCodeWorkflowId = nil
        codeWorkflowDraft = nil
        codeGitPRRevision = [:]
        codeGitCommitLogs = [:]
        codeGitCommitDiffByKey = [:]
        codeReviewResultByProject = [:]
        codeGitStashesByProject = [:]
        codeGitStatusSeq = [:]
        codeGitPRSeq = [:]
        codeGitBranchDiffRequests = [:]
        codeGitCommitLogRequests = [:]
        codeApprovalRules = []
        codeSkills = []
        accountSkills = []
        togglingSkillAutoInvokeSlugs.removeAll()
        codeSkillsFetchedAtByProject.removeAll()
        codeSubagentMetaByThreadId = [:]
        codeHoverPrewarmTask?.cancel()
        codeHoverPrewarmTask = nil
        codeAdjacentPrewarmTask?.cancel()
        codeAdjacentPrewarmTask = nil
        codeSidebarSearchTask?.cancel()
        codeSidebarSearchTask = nil
        localBridgeReloadDebounceTask?.cancel()
        localBridgeReloadDebounceTask = nil
        localBridgeReloadCoalescer.reset()
        invalidateLocalBridgeTransport()
        codeThreadBoxes.removeAll()
        codeSubagentBoxes.removeAll()
        codeThreadsById.removeAll()
        lastCodeCatalogSignature = nil
        codeCatalogIndex = .empty
        activeCodeScheduleIds = []
        codePendingApprovalCount = 0
        codeAttentionCount = 0
        codeHighestAttentionStatus = nil
        codeNotifiedAttentionCount = 0
        codeMenuBarMascotState = .idle
        codeLiveRunCount = 0
        codeScrollStateByThread.removeAll()
        codeScrollStateOrder.removeAll()
        codeHarnessConfig = nil
        codeProjectScriptsByProject = [:]
        codeProjectConfigByProject = [:]
        codeTurnErrorBanner = nil
        for task in codeMessageLoadTasks.values {
            task.cancel()
        }
        codeMessageLoadTasks = [:]
        codeLoadingMessageThreadIds = []
        codeSyncedMessageThreadIds = []
        codeSyncedMessageVersions = [:]
        localBridgePrefetchTask?.cancel()
        localBridgePrefetchTask = nil
        inFlightLocalRefreshTask?.cancel()
        inFlightLocalRefreshTask = nil
        codeMessageLoadErrorByThread = [:]
        codeWorkspaceTreeByKey = [:]
        codeWorkspaceTreeLoadingKeys = []
        codeTreeLoadingCounts = [:]
        codeTreeLoadSeq = [:]
        codeWorkspaceTreeErrorByKey = [:]
        isLoadingCodeTree = false
        codeNewThread = nil
        codeInspectorStore.clearNewThread()
        selectedCodeThreadId = nil
        codeThreadHistory = CodeThreadHistory()
        applyCodeInspectorState(forThreadId: nil)
        didUserSelectCodeThread = false
    }

    func applyThreadUpdateInMemory(_ updated: CodeThread, isLocal: Bool, insertIfMissing: Bool = true) {
        if updated.isSubagent {
            localThreadIds.insert(updated.id)
            if codeSubagentThreadsById[updated.id] != updated {
                codeSubagentThreadsById[updated.id] = updated
            }
            syncSubagentTabMeta(forSubagentThread: updated)
            return
        }
        pendingMinorLocalThreadUpdates.removeValue(forKey: updated.id)
        var updated = updated
        if updated.usage == nil {
            updated.usage = codeThreadUsage[updated.id]
        }
        let previous = updated.id == selectedCodeThreadId ? codeThread(id: updated.id) : nil
        assignIfChanged(\.localCodeState, localCodeState?.replacingThread(updated, insertIfMissing: insertIfMissing))
        if previous != nil {
            followComposerSettingsChangedElsewhere(previous: previous, current: updated)
        }
    }

    /// Rolls back only the mutated field(s) of an existing thread without resurrecting deleted entries.
    func rollbackCodeThread(
        id: String,
        isLocal: Bool,
        restore: (CodeThread) -> CodeThread
    ) {
        guard !pendingDeletedCodeThreadIds.contains(id) else {
            return
        }
        guard let current = localCodeState?.threads.first(where: { $0.id == id }) else { return }
        var restored = restore(current)
        if restored.usage == nil {
            restored.usage = current.usage ?? codeThreadUsage[id]
        }
        assignIfChanged(\.localCodeState, localCodeState?.replacingThread(restored, insertIfMissing: false))
    }

    /// Coalesces rapid `ready` and minor SSE thread updates (`title`, `next_prompt`, `thread_updated`) over a
    /// 100ms window into one `rebuildCodeCaches()` pass while updating mounted thread boxes immediately on frame 0.
    func applyMinorThreadUpdateInMemory(_ updated: CodeThread, isLocal: Bool) {
        if updated.isSubagent {
            localThreadIds.insert(updated.id)
            if codeSubagentThreadsById[updated.id] != updated {
                codeSubagentThreadsById[updated.id] = updated
            }
            syncSubagentTabMeta(forSubagentThread: updated)
            return
        }
        var stripped = updated
        stripped.usage = nil
        let previous = updated.id == selectedCodeThreadId ? codeThread(id: updated.id) : nil
        if codeThreadsById[updated.id] != stripped {
            codeThreadsById[updated.id] = stripped
        }
        if let box = codeThreadBoxes[updated.id], box.thread != stripped {
            box.thread = stripped
        }
        if previous != nil {
            followComposerSettingsChangedElsewhere(previous: previous, current: updated)
        }
        pendingMinorLocalThreadUpdates[updated.id] = updated
        scheduleMinorThreadUpdatesFlush()
    }

    private func scheduleMinorThreadUpdatesFlush() {
        guard minorThreadUpdateFlushTask == nil else { return }
        minorThreadUpdateFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self else { return }
            self.minorThreadUpdateFlushTask = nil
            let localBatch = self.pendingMinorLocalThreadUpdates
            self.pendingMinorLocalThreadUpdates.removeAll()
            guard !localBatch.isEmpty else { return }

            self.suppressCodeStateDiskCache = true
            defer { self.suppressCodeStateDiskCache = false }

            if var snap = self.localCodeState {
                for raw in localBatch.values {
                    var item = raw
                    if item.usage == nil { item.usage = self.codeThreadUsage[item.id] }
                    snap = snap.replacingThread(item, insertIfMissing: true)
                }
                self.assignIfChanged(\.localCodeState, snap)
            }
        }
    }

    func refreshCodeStateQuietly() async {
        await refreshLocalCodeStateOnly(hydrateSelected: false)
    }

    public func refreshCodeState() async {
        await refreshLocalCodeStateOnly(hydrateSelected: true)
    }

    /// Always false in local-first Morph Code.
    public var isSyncingRemoteCodeWorkspace: Bool {
        false
    }

    /// Resolves where a thread's messages are synced from (always the local daemon).
    public func codeThreadSyncSource(for threadId: String) -> CodeThreadSyncSource {
        .localBridge
    }

    func refreshLocalCodeStateOnly(hydrateSelected: Bool) async {
        Task { [weak self] in await self?.refreshCodeThreadGroups() }
        if hydrateSelected {
            localRefreshNeedsHydrateSelected = true
        }
        if let existing = inFlightLocalRefreshTask {
            await existing.value
            return
        }
        let fetchStartSeq = codeWorkspaceSnapshotSeq
        let task = Task { [weak self] in
            guard let self else { return }
            let previousShown = self.selectedCodeThread
            self.localCodeWorkspaceSyncCount += 1
            self.assignIfChanged(\.isSyncingLocalCodeWorkspace, true)
            defer {
                self.localCodeWorkspaceSyncCount = max(0, self.localCodeWorkspaceSyncCount - 1)
                self.assignIfChanged(\.isSyncingLocalCodeWorkspace, self.localCodeWorkspaceSyncCount > 0)
                self.localRefreshNeedsHydrateSelected = false
            }
            if let localResult = await self.fetchLocalCodeStateIfModified() {
                guard !Task.isCancelled else { return }
                let shouldHydrate = hydrateSelected || self.localRefreshNeedsHydrateSelected
                self.localRefreshNeedsHydrateSelected = false
                switch localResult {
                case .notModified:
                    self.assignIfChanged(\.localBridgeOnline, true)
                    if shouldHydrate {
                        self.scheduleSelectedCodeThreadHydration(forLocalSource: true)
                    }
                case .modified(let localSnap):
                    self.codeWorkspaceSnapshotSeq &+= 1
                    let pruneResult = self.pruneCompletedCodeOverlays(
                        isLocal: true,
                        snapshotStartSeq: fetchStartSeq,
                        incomingSnapshot: localSnap
                    )
                    let sanitizedSnap = self.snapshotPreservingActiveCodeOverlays(localSnap, isLocal: true)
                    let changed = self.assignIfChanged(\.localCodeState, sanitizedSnap)
                    if pruneResult.removedAny && !changed {
                        self.rebuildCodeCaches()
                    }
                    self.assignIfChanged(\.localBridgeOnline, true)
                    self.syncCodeSearchAndApprovalRulesFromState()
                    self.applyRemoteCodeComposerDefaults(sanitizedSnap.composerDefaults)
                    self.applyMacCodeTitleAutoRefresh(sanitizedSnap)
                    self.reconcileStaleCodeLiveRuns(refreshedLocal: true)
                    self.attachRunningCodeThreads()
                    self.scheduleLocalBridgePrefetch(from: sanitizedSnap)
                    if shouldHydrate {
                        self.scheduleSelectedCodeThreadHydration(forLocalSource: true)
                    } else {
                        self.reloadSelectedCodeThreadIfChanged(previousShown: previousShown, in: sanitizedSnap)
                    }
                }
            }
        }
        inFlightLocalRefreshTask = task
        await task.value
        if inFlightLocalRefreshTask == task {
            inFlightLocalRefreshTask = nil
        }
    }

    /// Reloads the open thread when a freshly arrived snapshot updated it or its messages have not loaded yet.
    private func reloadSelectedCodeThreadIfChanged(previousShown: CodeThread?, in snapshot: MorphCodeStateSnapshot) {
        guard let shown = selectedCodeThread,
              let current = snapshot.threads.first(where: { $0.id == shown.id }) else {
            return
        }
        followComposerSettingsChangedElsewhere(previous: previousShown, current: current)
        let syncedRevision = codeSyncedMessageVersions[current.id]?.revision
        // A newly observed edit supersedes an older fetch even during a live run. Unchanged snapshots still coalesce.
        let newMessageRevision = current.messageRevision != previousShown?.messageRevision
            && current.messageRevision != syncedRevision
        let activeRun = codeLiveRuns[current.id]
        let needsRunPromptSync = activeRun.map { $0.isExternallyAttached && !$0.hasSyncedAttachedTurnPrompt } ?? false
        let needsLoad = CodeThreadSyncPresentation.shouldReloadOnSnapshot(
            updatedAtChanged: current.updatedAt != previousShown?.updatedAt
                || (codeSyncedMessageVersions[current.id] != nil && current.messageRevision != syncedRevision),
            hasMessages: !(codeMessagesByThread[current.id]?.isEmpty ?? true),
            hasSyncedOnce: codeSyncedMessageThreadIds.contains(current.id),
            hasLoadError: codeMessageLoadErrorByThread[current.id] != nil,
            isLoading: codeLoadingMessageThreadIds.contains(current.id) || codeMessageLoadTasks[current.id] != nil,
            hasActiveRun: activeRun != nil,
            messageRevisionChanged: newMessageRevision,
            needsRunPromptSync: needsRunPromptSync
        )
        guard needsLoad else { return }
        Task {
            await loadCodeMessages(threadId: current.id, force: newMessageRevision)
            markCodeThreadReadIfViewing(current.id)
        }
    }

    /// Updates selection from the refreshed workspace immediately and hydrates the selected thread's messages
    /// in the background only when this source owns it, so pull-to-refresh never stalls on a slow thread load
    /// or fires duplicate fetches for the same thread.
    private func scheduleSelectedCodeThreadHydration(forLocalSource isLocalSource: Bool) {
        let previousThreadId = selectedCodeThreadId
        let nextThreadId = CodeThreadSelectionPolicy.resolveHydratedSelectionId(
            currentSelectedId: selectedCodeThreadId,
            threads: codeThreads
        )
        if nextThreadId != selectedCodeThreadId {
            saveCurrentCodeDraft()
            selectedCodeThreadId = nextThreadId
            restoreCurrentCodeDraft()
            clearCodeComposerReferences()
        }
        let threadSelectionChanged = selectedCodeThreadId != previousThreadId
        guard let current = selectedCodeThread else {
            return
        }
        guard isLocalCodeThread(current.id) == isLocalSource else { return }
        let savedDraft = codeDraftsByKey[CodeComposerDraftKey.thread(current.id)]
        let hasLiveRun = codeLiveRuns[current.id] != nil
        let hasPendingDraftModel = hasLiveRun && !(savedDraft?.pendingModel?.isEmpty ?? true)
        if CodeComposerDefaults.shouldAdoptThreadSettingsOnHydration(
            threadSelectionChanged: threadSelectionChanged,
            hasLiveRun: hasLiveRun,
            hasPendingSaveTask: codeComposerSettingsSaveTasks[current.id] != nil,
            hasPendingDraftModel: hasPendingDraftModel
        ) {
            adoptComposerSettings(of: current)
        } else if threadSelectionChanged, hasPendingDraftModel, let pendingModel = savedDraft?.pendingModel {
            assignIfChanged(\.selectedCodeModel, pendingModel)
            assignIfChanged(
                \.selectedCodeEffort,
                savedDraft?.pendingEffort ?? current.reasoningEffort ?? preferredCodeEffort(for: pendingModel)
            )
        }
        hydrateCachedCodeMessagesIfNeeded(threadId: current.id)
        let threadId = current.id
        Task { [weak self] in
            guard let self else { return }
            await self.loadCodeMessages(threadId: threadId, force: false)
            self.markCodeThreadReadIfViewing(threadId)
        }
    }

    /// Saves the model, effort and permission mode picked in an open thread's composer on the thread, so the
    /// member's other devices open it on the same pick before anything is sent. Picks in quick succession go out once.
    public func saveCodeComposerSettings(
        threadId: String,
        model: String,
        effort: CodeReasoningEffort,
        accessMode: CodeAccessMode
    ) {
        guard let thread = codeThread(id: threadId) else { return }
        let hadPendingSave = codeComposerSettingsSaveTasks[threadId] != nil
        codeComposerSettingsSaveTasks[threadId]?.cancel()
        if !hadPendingSave, thread.model == model, thread.reasoningEffort == effort, thread.accessMode == accessMode {
            codeComposerSettingsSaveTasks[threadId] = nil
            return
        }
        let isLocal = isLocalCodeThread(threadId)
        // Optimistically update the thread in memory and SQLite cache so rapid thread switches or restarts
        // always retain the session's last-chosen engine and effort.
        applyThreadUpdateInMemory(
            thread.withOptimistic(model: model, reasoningEffort: effort, accessMode: accessMode),
            isLocal: isLocal,
            insertIfMissing: false
        )
        codeComposerSettingsSaveTasks[threadId] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled { self.codeComposerSettingsSaveTasks[threadId] = nil }
            }
            do {
                let updated = try await self.codeTransport(local: isLocal).updateCodeThreadComposerSettings(
                    threadId: threadId,
                    model: model,
                    reasoningEffort: effort,
                    accessMode: accessMode
                )
                guard !Task.isCancelled else { return }
                self.applyThreadUpdateInMemory(updated, isLocal: isLocal, insertIfMissing: false)
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                self.showError(L("Failed to save the thread's model setting: %@", error.localizedDescription))
            }
        }
    }

    /// Moves the composer to the model, effort or permission mode another device just gave the open thread, by a
    /// saved pick or a switch of its running turn. A pick made here and not yet sent stays.
    func followComposerSettingsChangedElsewhere(previous: CodeThread?, current: CodeThread) {
        guard current.id == selectedCodeThreadId,
              codeComposerSettingsSaveTasks[current.id] == nil,
              let next = CodeComposerSettingsSync.followedSelection(
                  previous: previous,
                  current: current,
                  composer: .init(model: selectedCodeModel, effort: selectedCodeEffort, accessMode: selectedCodeAccessMode)
              ) else { return }
        assignIfChanged(\.selectedCodeModel, next.model)
        assignIfChanged(\.selectedCodeEffort, next.effort)
        assignIfChanged(\.selectedCodeAccessMode, next.accessMode)
    }

    /// Persists the member's last-chosen Morph Code model locally and syncs it to the server for Mac ↔ iOS parity.
    public func rememberCodeDefaultModel(_ modelId: String) {
        if codeComposerDefaults.rememberModel(modelId) {
            codeComposerDefaults.save()
            scheduleCodeComposerDefaultsSync()
        }
    }

    /// Persists the member's last-chosen effort for `modelId`'s engine family locally and syncs it across devices.
    public func rememberCodeDefaultEffort(_ effort: CodeReasoningEffort, for modelId: String) {
        if codeComposerDefaults.rememberEffort(effort, for: modelId) {
            codeComposerDefaults.save()
            scheduleCodeComposerDefaultsSync()
        }
    }

    /// Debounces syncing default model and per-engine effort preferences to the local `morphcode` daemon.
    private func scheduleCodeComposerDefaultsSync() {
        codeComposerDefaultsSyncTask?.cancel()
        let snapshot = codeComposerDefaults
        codeComposerDefaultsSyncTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled { self.codeComposerDefaultsSyncTask = nil }
            }
            let defaultModel = snapshot.defaultModel
            let efforts = snapshot.encodedEffortByModel
            if self.localBridgeOnline, let local = try? await self.codeTransport(local: true) {
                _ = try? await local.saveCodeComposerDefaults(defaultModel: defaultModel, effortByModel: efforts)
            }
        }
    }

    /// Applies daemon-synced default model and per-engine effort preferences.
    func applyRemoteCodeComposerDefaults(_ remote: CodeComposerDefaults?) {
        guard let remote else { return }
        let preferRemote = codeComposerDefaultsSyncTask == nil
        guard codeComposerDefaults.merge(remote: remote, preferRemote: preferRemote) else { return }
        codeComposerDefaults.save()
        if selectedCodeThread == nil, preferRemote, codeComposerText.isEmpty {
            assignIfChanged(\.selectedCodeModel, codeComposerDefaults.defaultModel)
            assignIfChanged(\.selectedCodeEffort, preferredCodeEffort(for: codeComposerDefaults.defaultModel))
        }
    }

    /// Turns thread title auto-refresh on or off and saves it on the local `morphcode` daemon.
    public func setCodeTitleAutoRefresh(_ enabled: Bool) {
        guard enabled != codeTitleAutoRefresh else { return }
        codeTitleAutoRefresh = enabled
        codeTitleAutoRefreshUnsaved = true
        scheduleCodeTitleAutoRefreshSync()
    }

    private func scheduleCodeTitleAutoRefreshSync() {
        codeTitleAutoRefreshSyncTask?.cancel()
        codeTitleAutoRefreshSyncTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled { self.codeTitleAutoRefreshSyncTask = nil }
            }
            let value = self.codeTitleAutoRefresh
            if self.localBridgeOnline, let local = try? await self.codeTransport(local: true),
               (try? await local.saveCodeTitleAutoRefresh(value)) != nil {
                self.codeTitleAutoRefreshPushedToLocal = value
            }
        }
    }

    /// Keeps the local daemon on the user's title auto-refresh switch.
    func applyMacCodeTitleAutoRefresh(_ snapshot: MorphCodeStateSnapshot) {
        let daemonValue = snapshot.titleAutoRefresh
        if codeTitleAutoRefreshUnsaved, (daemonValue ?? true) == codeTitleAutoRefresh {
            codeTitleAutoRefreshUnsaved = false
        }
        if let value = CodeTitleAutoRefreshSync.adoptedValue(current: codeTitleAutoRefresh, remote: daemonValue, hasUnsavedLocalChange: codeTitleAutoRefreshUnsaved) {
            assignIfChanged(\.codeTitleAutoRefresh, value)
        }
        if codeTitleAutoRefreshSyncTask == nil,
           CodeTitleAutoRefreshSync.needsPush(
               value: codeTitleAutoRefresh,
               daemonValue: daemonValue,
               lastPushed: codeTitleAutoRefreshPushedToLocal
           ) {
            scheduleCodeTitleAutoRefreshSync()
        }
    }

    /// Returns the last effort saved for `modelId`'s engine family, clamped to the model's supported levels.
    public func preferredCodeEffort(
        for modelId: String,
        in options: [CodeModelOption]? = nil
    ) -> CodeReasoningEffort {
        codeComposerDefaults.preferredEffort(for: modelId, in: options ?? availableCodeModels)
    }

    /// Sets the composer to the model, place, permission mode and effort the thread last ran with.
    func adoptComposerSettings(of thread: CodeThread) {
        assignIfChanged(\.selectedCodeModel, thread.model)
        assignIfChanged(\.selectedCodeTarget, codeTarget(of: thread))
        if let mode = thread.accessMode {
            assignIfChanged(\.selectedCodeAccessMode, mode)
        }
        if let effort = thread.reasoningEffort {
            assignIfChanged(\.selectedCodeEffort, effort)
        } else {
            assignIfChanged(\.selectedCodeEffort, preferredCodeEffort(for: thread.model))
        }
    }

    /// Shows the member's Mac workspace that just arrived: what the Mac sent a phone, or this Mac's bridge after it
    /// changed. Turns that started there are followed, and the open thread's conversation reloads when the Mac
    /// changed it or when its messages have not loaded yet (for example right after a bridge restart).
    func applyMacWorkspace(_ snapshot: MorphCodeStateSnapshot, snapshotStartSeq: UInt64? = nil) {
        let previousShown = selectedCodeThread
        codeWorkspaceSnapshotSeq &+= 1
        let pruneResult = pruneCompletedCodeOverlays(
            isLocal: true,
            snapshotStartSeq: snapshotStartSeq,
            incomingSnapshot: snapshot
        )
        let sanitizedSnap = snapshotPreservingActiveCodeOverlays(snapshot, isLocal: true)
        let changed = assignIfChanged(\.localCodeState, sanitizedSnap)
        if pruneResult.removedAny && !changed {
            rebuildCodeCaches()
        }
        assignIfChanged(\.localBridgeOnline, true)
        applyRemoteCodeComposerDefaults(sanitizedSnap.composerDefaults)
        applyMacCodeTitleAutoRefresh(sanitizedSnap)
        reconcileStaleCodeLiveRuns(refreshedLocal: true)
        attachRunningCodeThreads()
        reloadSelectedCodeThreadIfChanged(previousShown: previousShown, in: sanitizedSnap)
        scheduleLocalSQLiteMessagePrewarm()
        scheduleLocalBridgePrefetch(from: sanitizedSnap)
        if pruneResult.needsVerificationRefresh {
            Task { [weak self] in
                await self?.refreshLocalCodeStateOnly(hydrateSelected: false)
            }
        }
    }

    /// Background-warms up to 6 active local sidebar threads sequentially from the loopback bridge off `@MainActor`
    /// (decoding, merging, diffing, and prewarming Markdown/syntax caches) so even the first click on any recent
    /// session opens straight from warm RAM with zero HTTP fetch or main-thread JSON/Markdown work.
    func scheduleLocalBridgePrefetch(from snapshot: MorphCodeStateSnapshot) {
        guard localBridgeOnline else {
            localBridgePrefetchTask?.cancel()
            localBridgePrefetchTask = nil
            return
        }
        let now = Date()
        if isCodeScrolling {
            return
        }
        if let last = lastLocalBridgePrefetchAt, now.timeIntervalSince(last) < 2.0 {
            return
        }
        localBridgePrefetchTask?.cancel()
        lastLocalBridgePrefetchAt = now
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
                codeSyncedMessageVersions[thread.id] != thread.messageVersion
                    && !codeLoadingMessageThreadIds.contains(thread.id)
                    && thread.id != selectedCodeThreadId
            }
        guard !candidates.isEmpty else {
            localBridgePrefetchTask = nil
            return
        }
        let targets = Array(candidates)
        localBridgePrefetchTask = Task(priority: .utility) { [weak self] in
            // Yield briefly so the active open thread's initial fetch and first paint get full priority.
            try? await Task.sleep(for: .milliseconds(250))
            for thread in targets {
                guard !Task.isCancelled, let self,
                      self.localBridgeOnline else {
                    return
                }
                if self.codeSyncedMessageVersions[thread.id] == thread.messageVersion
                    || self.codeLoadingMessageThreadIds.contains(thread.id)
                    || self.selectedCodeThreadId == thread.id
                    || self.pendingDeletedCodeThreadIds.contains(thread.id) {
                    continue
                }
                let appliedSeq = self.codeMessageAppliedSeq[thread.id] ?? 0
                let mutGen = self.codeMessageMutationSeq[thread.id] ?? 0
                let existingBefore = self.codeMessagesByThread[thread.id] ?? self.prewarmedCodeMessagesByThread[thread.id] ?? []
                let syncedRev = self.codeSyncedMessageVersions[thread.id]?.revision
                let allowDelta = CodeMessagePagination.shouldAllowDeltaFetch(
                    force: false,
                    existingCount: existingBefore.count,
                    knownOmittedOlderCount: self.codeThreadOmittedOlderCountByThread[thread.id],
                    threadMessageRevision: thread.messageRevision,
                    syncedMessageRevision: syncedRev
                )
                let afterId = allowDelta ? existingBefore.last?.id : nil
                guard let transport = try? await self.codeTransport(local: true),
                      let result = try? await transport.fetchCodeMessagesPageIfModified(
                        threadId: thread.id,
                        before: nil,
                        limit: 80,
                        after: afterId
                      ) else {
                    continue
                }
                guard !Task.isCancelled else { return }
                if self.codeLoadingMessageThreadIds.contains(thread.id)
                    || (self.codeMessageAppliedSeq[thread.id] ?? 0) != appliedSeq
                    || (self.codeMessageMutationSeq[thread.id] ?? 0) != mutGen
                    || self.selectedCodeThreadId == thread.id
                    || self.pendingDeletedCodeThreadIds.contains(thread.id) {
                    continue
                }
                guard case .modified(let res) = result else {
                    if !existingBefore.isEmpty {
                        if !self.codeSyncedMessageThreadIds.contains(thread.id) {
                            self.codeSyncedMessageThreadIds.insert(thread.id)
                        }
                        self.codeSyncedMessageVersions[thread.id] = thread.messageVersion
                    }
                    continue
                }
                let existing = self.codeMessagesByThread[thread.id] ?? self.prewarmedCodeMessagesByThread[thread.id] ?? []
                let existingHasMore = self.codeThreadHasMoreByThread[thread.id]
                let latest = res.messages
                let latestHasMore = res.hasMore ?? false
                let latestTotalCount = res.totalCount
                let resolvedThread = res.thread ?? thread
                let revisionChanged = self.codeSyncedMessageVersions[thread.id]?.revision != resolvedThread.messageRevision
                let isDelta = res.isDelta
                let knownOmitted = self.codeThreadOmittedOlderCountByThread[thread.id]
                let (mergedMessages, mergedHasMore, mergedTotalCount, messagesChanged, estimatedBytes) = await Task.detached(priority: .utility) {
                    if isDelta {
                        let (nextMsgs, changed) = Self.mergeDeltaCodeMessages(existing: existing, delta: latest)
                        if changed || existing.isEmpty {
                            MorphMarkdownText.prewarm(messages: nextMsgs, tailLimit: 12, linkFiles: true)
                        }
                        let bytes = nextMsgs.reduce(0) { $0 + $1.estimatedMemoryBytes }
                        return (nextMsgs, existingHasMore ?? false, latestTotalCount ?? nextMsgs.count, changed, bytes)
                    }
                    let merged = CodeMessagePagination.mergeLatestPage(
                        existing: existing,
                        existingHasMore: existingHasMore,
                        latest: latest,
                        latestHasMore: latestHasMore,
                        latestTotalCount: latestTotalCount,
                        messageRevisionChanged: revisionChanged
                    )
                    let changed = existing != merged.messages
                    if changed || existing.isEmpty {
                        MorphMarkdownText.prewarm(messages: merged.messages, tailLimit: 12, linkFiles: true)
                    }
                    let bytes = merged.messages.reduce(0) { $0 + $1.estimatedMemoryBytes }
                    return (merged.messages, merged.hasMore, merged.totalCount, changed, bytes)
                }.value
                guard !Task.isCancelled else { return }
                if self.codeLoadingMessageThreadIds.contains(thread.id)
                    || (self.codeMessageAppliedSeq[thread.id] ?? 0) != appliedSeq
                    || (self.codeMessageMutationSeq[thread.id] ?? 0) != mutGen
                    || self.selectedCodeThreadId == thread.id
                    || self.pendingDeletedCodeThreadIds.contains(thread.id) {
                    continue
                }
                if isDelta && !CodeMessagePagination.isDeltaResultConsistent(
                    mergedCount: mergedMessages.count,
                    omittedOlderCount: knownOmitted,
                    serverTotalCount: latestTotalCount
                ) {
                    self.codeThreadOmittedOlderCountByThread.removeValue(forKey: thread.id)
                    self.codeSyncedMessageVersions.removeValue(forKey: thread.id)
                    continue
                }
                if messagesChanged || (self.codeMessagesByThread[thread.id] == nil && !mergedMessages.isEmpty) {
                    self.setCodeMessages(mergedMessages, for: thread.id, precomputedBytes: estimatedBytes)
                }
                self.removePrewarmedCodeMessages(for: thread.id)
                if !self.codeSyncedMessageThreadIds.contains(thread.id) {
                    self.codeSyncedMessageThreadIds.insert(thread.id)
                }
                self.codeSyncedMessageVersions[thread.id] = resolvedThread.messageVersion
                self.touchCodeMessageCache(threadId: thread.id)
                if self.codeThreadHasMoreByThread[thread.id] != mergedHasMore {
                    self.codeThreadHasMoreByThread[thread.id] = mergedHasMore
                }
                if self.codeThreadTotalCountByThread[thread.id] != mergedTotalCount {
                    self.codeThreadTotalCountByThread[thread.id] = mergedTotalCount
                }
                if !isDelta {
                    self.codeThreadOmittedOlderCountByThread[thread.id] = max(0, mergedTotalCount - mergedMessages.count)
                }
                if messagesChanged {
                    self.store.cacheCodeMessagesAsync(mergedMessages, threadId: thread.id)
                }
            }
        }
    }

    private var currentCodeLocation: CodeThreadHistory.Location? {
        if let id = selectedCodeThreadId { return .thread(id) }
        return codeNewThread.map {
            .draft($0, baseBranch: codeNewThreadBaseBranch, model: selectedCodeModel,
                   effort: selectedCodeEffort, access: selectedCodeAccessMode)
        }
    }

    private func canOpenCodeLocation(_ location: CodeThreadHistory.Location) -> Bool {
        switch location {
        case .thread(let id):
            return !pendingDeletedCodeThreadIds.contains(id)
                && listedCodeThreads.contains { $0.id == id }
        case .draft(let draft, _, _, _, _):
            return draft.projectId == nil || codeProjects.contains { $0.id == draft.projectId }
        }
    }

    private var allowsCodeHistory: Bool {
        appMode == .code && codeDestination == .threads && pendingDraftCodeRun == nil
            && !isCreatingDraftedThread && !isCommandPalettePresented && !isSettingsPresented
    }

    func canNavigateCodeThread(_ direction: CodeThreadHistory.Direction) -> Bool {
        allowsCodeHistory && codeThreadHistory.target(direction, from: currentCodeLocation, isAvailable: canOpenCodeLocation) != nil
    }

    @discardableResult
    func navigateCodeThread(_ direction: CodeThreadHistory.Direction) -> Bool {
        guard allowsCodeHistory,
              let target = codeThreadHistory.move(direction, from: currentCodeLocation, isAvailable: canOpenCodeLocation)
        else { return false }
        switch target {
        case .thread(let id):
            guard let thread = codeThread(id: id) else { return false }
            prepareSelectCodeThread(thread, recordVisit: false)
            Task { await selectCodeThread(thread, alreadyPrepared: true) }
        case .draft(let draft, let baseBranch, let model, let effort, let access):
            clearOpenCodeThreadSelection(defaultProjectId: draft.projectId, openThreadsDestination: true)
            codeNewThread = draft
            codeNewThreadBaseBranch = baseBranch
            selectedCodeTarget = draft.mode.target
            selectedCodeModel = model
            selectedCodeEffort = effort
            selectedCodeAccessMode = access
        }
        return true
    }

    /// Synchronously prepares selection state and local-cache hydration before pushing/opening a thread view so
    /// drafts are saved under the previous thread and cached messages render on frame 0 without a blank flash.
    /// Idempotent when called again for the already-selected thread (e.g. from `selectCodeThread` right after tap).
    public func prepareSelectCodeThread(_ thread: CodeThread) {
        prepareSelectCodeThread(thread, recordVisit: true)
    }

    private func prepareSelectCodeThread(_ thread: CodeThread, recordVisit: Bool) {
        let alreadyActive = selectedCodeThreadId == thread.id
            && codeNewThread == nil
            && codeDestination == .threads
        if !alreadyActive {
            if recordVisit { codeThreadHistory.visit(.thread(thread.id), from: currentCodeLocation) }
            saveCurrentCodeDraft()
            assignIfChanged(\.codeDestination, .threads)
            if codeNewThread != nil { codeNewThread = nil }
            if pendingDraftCodeRun != nil { pendingDraftCodeRun = nil }
            selectedCodeThreadId = thread.id
            didUserSelectCodeThread = true
            restoreCurrentCodeDraft()
            clearCodeComposerReferences()
        } else {
            didUserSelectCodeThread = true
        }
        hydrateCachedCodeMessagesIfNeeded(threadId: thread.id)
        let latest = codeThread(id: thread.id) ?? thread
        let priorStatus = codeVisualStatus(of: latest)
        let prevStickyId = stickyTriageThreadId
        let prevStickyStatus = stickyTriageStatus
        if priorStatus == .completedUnread || priorStatus == .failed {
            assignIfChanged(\.stickyTriageThreadId, latest.id)
            assignIfChanged(\.stickyTriageStatus, priorStatus)
        } else if stickyTriageThreadId != latest.id {
            assignIfChanged(\.stickyTriageThreadId, nil)
            assignIfChanged(\.stickyTriageStatus, nil)
        }
        if stickyTriageThreadId != prevStickyId || stickyTriageStatus != prevStickyStatus {
            rebuildCodeCatalogIndex()
        }
        if latest.isNeedsReview && isCodeScheduleRun(latest) {
            assignIfChanged(\.inlineReviewScheduledThreadId, latest.id)
        } else if inlineReviewScheduledThreadId != latest.id {
            assignIfChanged(\.inlineReviewScheduledThreadId, nil)
        }
        assignIfChanged(\.keptUnreadThreadId, nil)
        let savedDraft = codeDraftsByKey[CodeComposerDraftKey.thread(latest.id)]
        if codeLiveRuns[latest.id] != nil, let pendingModel = savedDraft?.pendingModel, !pendingModel.isEmpty {
            assignIfChanged(\.selectedCodeModel, pendingModel)
            assignIfChanged(
                \.selectedCodeEffort,
                savedDraft?.pendingEffort ?? latest.reasoningEffort ?? preferredCodeEffort(for: pendingModel)
            )
        } else {
            assignIfChanged(\.selectedCodeModel, latest.model)
            assignIfChanged(
                \.selectedCodeEffort,
                latest.reasoningEffort ?? preferredCodeEffort(for: latest.model)
            )
        }
        assignIfChanged(\.selectedCodeTarget, codeTarget(of: latest))
        assignIfChanged(\.selectedCodeAccessMode, latest.accessMode ?? .defaultPermissions)
        markCodeThreadReadIfViewing(thread.id)
        if latest.isNeedsReview {
            _ = startDismissCodeThreadReview(id: latest.id)
        }
        scheduleAdjacentCodeThreadPrewarm(around: thread.id)
    }

    public func selectCodeThread(_ thread: CodeThread, alreadyPrepared: Bool = false) async {
        if !alreadyPrepared {
            prepareSelectCodeThread(thread)
        }
        let latest = codeThread(id: thread.id) ?? thread
        let hasFreshCache = !(codeMessagesByThread[thread.id]?.isEmpty ?? true)
            && codeSyncedMessageVersions[thread.id] == latest.messageVersion
            && codeLiveRuns[thread.id] == nil
            && codeMessageLoadErrorByThread[thread.id] == nil
        if !hasFreshCache {
            await loadCodeMessages(threadId: thread.id, force: false)
        }
        if codeThreadMayHaveSwarm(thread.id) {
            Task { [weak self] in
                await self?.refreshCodeSwarm(threadId: thread.id)
            }
        }
    }

    /// Returns true only when a thread already has cached swarm state or shows swarm commands/tool activity,
    /// avoiding an unconditional `/swarm` HTTP request on every thread click.
    func codeThreadMayHaveSwarm(_ threadId: String) -> Bool {
        if codeSwarmsByThreadId[threadId] != nil { return true }
        if let thread = codeThread(id: threadId),
           thread.title.lowercased().hasPrefix("swarm:") {
            return true
        }
        if let run = codeLiveRuns[threadId] {
            if let prompt = run.pendingPrompt?.lowercased(),
               prompt.contains("/swarm") || prompt.contains("/teamwork") {
                return true
            }
            if run.entries.contains(where: Self.blockIndicatesSwarm) {
                return true
            }
        }
        if let messages = codeMessagesByThread[threadId] {
            for msg in messages {
                if msg.role == "user" {
                    let lower = msg.content.lowercased()
                    if lower.contains("/swarm") || lower.contains("/teamwork") {
                        return true
                    }
                }
                if let blocks = msg.blocks, blocks.contains(where: Self.blockIndicatesSwarm) {
                    return true
                }
            }
        }
        return false
    }

    private static func blockIndicatesSwarm(_ block: CodeTurnBlock) -> Bool {
        if let tool = block.toolName?.lowercased(),
           tool.contains("swarm") || tool.contains("teamwork") {
            return true
        }
        if let title = block.title?.lowercased(),
           title.contains("swarm") {
            return true
        }
        return false
    }

    /// Prewarms a hovered sidebar Code thread after a brief 40ms dwell: decodes SQLite messages & Markdown AST off
    /// `@MainActor`, then prewarms selectable attributed strings on `@MainActor` so clicking renders on frame 1.
    public func prewarmCodeThreadOnHover(_ threadId: String) {
        guard !threadId.isEmpty,
              threadId != selectedCodeThreadId,
              !pendingDeletedCodeThreadIds.contains(threadId) else {
            return
        }
        let existingMessages = codeMessagesByThread[threadId] ?? prewarmedCodeMessagesByThread[threadId]
        let store = self.store
        let displayScale = Self.currentDisplayScale
        codeHoverPrewarmTask?.cancel()
        codeHoverPrewarmTask = Task(priority: .utility) { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled else { return }
            let loaded: (messages: [CodeMessage], bytes: Int)? = await Task.detached(priority: .utility) {
                let loaded: [CodeMessage]
                if let existingMessages, !existingMessages.isEmpty {
                    loaded = existingMessages
                } else if let cached = try? store.cachedCodeMessages(threadId: threadId), !cached.isEmpty {
                    loaded = cached
                } else {
                    return nil
                }
                guard !Task.isCancelled else { return nil }
                MorphMarkdownText.prewarm(messages: loaded, tailLimit: 12, linkFiles: true)
                let bytes = loaded.reduce(0) { $0 + $1.estimatedMemoryBytes }
                return (loaded, bytes)
            }.value
            guard !Task.isCancelled,
                  let self,
                  let loaded,
                  !loaded.messages.isEmpty,
                  !self.pendingDeletedCodeThreadIds.contains(threadId) else {
                return
            }
            if !self.hasUnobservedCodeMessages(for: threadId),
               self.prewarmedCodeMessagesByThread[threadId] == nil {
                self.storePrewarmedCodeMessages(loaded.messages, for: threadId, precomputedBytes: loaded.bytes)
            }
            if !self.isCodeScrolling {
                await MorphMarkdownText.prewarmSelectableContentCooperative(
                    messages: loaded.messages,
                    tailLimit: 8,
                    linkFiles: true,
                    displayScale: displayScale
                )
            }
        }
    }

    /// Prewarms the previous and next threads in `codeCatalogIndex.orderedNavigationIds` after 120ms idle
    /// so `⌥⌘↑`/`⌥⌘↓` and adjacent clicks hit hot SQLite/Markdown/attributed-string caches.
    func scheduleAdjacentCodeThreadPrewarm(around currentId: String) {
        codeAdjacentPrewarmTask?.cancel()
        var neighbors: [String] = []
        for delta in [1, -1] {
            if let nextId = codeCatalogIndex.adjacentThreadId(from: currentId, delta: delta),
               nextId != currentId,
               !pendingDeletedCodeThreadIds.contains(nextId),
               !neighbors.contains(nextId) {
                neighbors.append(nextId)
            }
        }
        guard !neighbors.isEmpty else {
            codeAdjacentPrewarmTask = nil
            return
        }
        let store = self.store
        let displayScale = Self.currentDisplayScale
        codeAdjacentPrewarmTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            for neighborId in neighbors {
                guard !Task.isCancelled, let self,
                      !self.pendingDeletedCodeThreadIds.contains(neighborId) else {
                    return
                }
                let inMemory = self.codeMessagesByThread[neighborId] ?? self.prewarmedCodeMessagesByThread[neighborId]
                let loaded: (messages: [CodeMessage], bytes: Int) = await Task.detached(priority: .utility) {
                    let msgs: [CodeMessage]
                    if let inMemory, !inMemory.isEmpty {
                        msgs = inMemory
                    } else if let cached = try? store.cachedCodeMessages(threadId: neighborId), !cached.isEmpty {
                        msgs = cached
                    } else {
                        return ([], 0)
                    }
                    guard !Task.isCancelled else { return ([], 0) }
                    MorphMarkdownText.prewarm(messages: msgs, tailLimit: 12, linkFiles: true)
                    let bytes = msgs.reduce(0) { $0 + $1.estimatedMemoryBytes }
                    return (msgs, bytes)
                }.value
                guard !Task.isCancelled,
                      !self.pendingDeletedCodeThreadIds.contains(neighborId),
                      !loaded.messages.isEmpty else {
                    continue
                }
                if !self.hasUnobservedCodeMessages(for: neighborId),
                   self.prewarmedCodeMessagesByThread[neighborId] == nil {
                    self.storePrewarmedCodeMessages(loaded.messages, for: neighborId, precomputedBytes: loaded.bytes)
                }
                if !self.isCodeScrolling {
                    await MorphMarkdownText.prewarmSelectableContentCooperative(
                        messages: loaded.messages,
                        tailLimit: 8,
                        linkFiles: true,
                        displayScale: displayScale
                    )
                }
            }
        }
    }

    public func refreshCodeSwarm(threadId: String) async {
        let isLocal = isLocalCodeThread(threadId)
        codeSwarmLoadSeq[threadId, default: 0] &+= 1
        let seq = codeSwarmLoadSeq[threadId]!
        do {
            let swarm = try await codeTransport(local: isLocal).fetchCodeSwarm(threadId: threadId)
            guard !Task.isCancelled,
                  codeSwarmLoadSeq[threadId] == seq,
                  !pendingDeletedCodeThreadIds.contains(threadId) else {
                return
            }
            if let swarm {
                codeSwarmsByThreadId[threadId] = swarm
                if swarm.threadId != threadId {
                    codeSwarmsByThreadId[swarm.threadId] = swarm
                }
            } else {
                codeSwarmsByThreadId.removeValue(forKey: threadId)
            }
        } catch {
            // Non-fatal: older daemons without /swarm endpoint silently ignore.
        }
    }

    public func killCodeSwarmWorker(threadId: String, name: String, removeWorktree: Bool = false) async {
        let isLocal = isLocalCodeThread(threadId)
        do {
            _ = try await codeTransport(local: isLocal).killCodeSwarmWorker(
                threadId: threadId,
                name: name,
                removeWorktree: removeWorktree
            )
            await refreshCodeSwarm(threadId: threadId)
            showInfo(L("Stopped swarm worker '%@'.", name))
        } catch {
            showInfo(L("Failed to stop swarm worker: %@", error.localizedDescription))
        }
    }

    private static let maxInMemoryCodeMessageThreads = 24
    private static let maxInMemoryCodeMessageBytes = 24 * 1024 * 1024
    private static let maxPrewarmedCodeMessageThreads = 10
    private static let maxPrewarmedCodeMessageBytes = 8 * 1024 * 1024
    private static let maxSinglePrewarmThreadBytes = 2 * 1024 * 1024

    /// Stores speculatively prewarmed messages with strict per-thread and cumulative byte budgets so
    /// long-lived multi-MB threads never bloat RAM before the user opens them.
    func storePrewarmedCodeMessages(_ messages: [CodeMessage], for threadId: String, precomputedBytes: Int? = nil) {
        let estimatedBytes = precomputedBytes ?? messages.reduce(0) { $0 + $1.estimatedMemoryBytes }
        guard estimatedBytes <= Self.maxSinglePrewarmThreadBytes else { return }
        prewarmedCodeMessagesByThread[threadId] = messages
        prewarmedCodeMessageBytesByThread[threadId] = estimatedBytes
        prewarmedCodeMessageAccessOrder.removeAll { $0 == threadId }
        prewarmedCodeMessageAccessOrder.append(threadId)

        var totalBytes = prewarmedCodeMessageBytesByThread.values.reduce(0, +)
        var idx = 0
        while (prewarmedCodeMessagesByThread.count > Self.maxPrewarmedCodeMessageThreads
               || totalBytes > Self.maxPrewarmedCodeMessageBytes),
              idx < prewarmedCodeMessageAccessOrder.count {
            let candidate = prewarmedCodeMessageAccessOrder[idx]
            if candidate == threadId {
                idx += 1
                continue
            }
            prewarmedCodeMessagesByThread.removeValue(forKey: candidate)
            if let removed = prewarmedCodeMessageBytesByThread.removeValue(forKey: candidate) {
                totalBytes -= removed
            }
            prewarmedCodeMessageAccessOrder.remove(at: idx)
        }
    }

    @discardableResult
    func removePrewarmedCodeMessages(for threadId: String) -> [CodeMessage]? {
        prewarmedCodeMessageBytesByThread.removeValue(forKey: threadId)
        prewarmedCodeMessageAccessOrder.removeAll { $0 == threadId }
        return prewarmedCodeMessagesByThread.removeValue(forKey: threadId)
    }

    /// Drops speculative prewarm buffers and aggressively trims cold threads under OS memory pressure.
    func trimInMemoryCodeCachesForMemoryPressure() {
        prewarmedCodeMessagesByThread.removeAll()
        prewarmedCodeMessageBytesByThread.removeAll()
        prewarmedCodeMessageAccessOrder.removeAll()
        if let selected = selectedCodeThreadId {
            touchCodeMessageCache(threadId: selected)
        }
    }

    /// Decodes cached SQLite conversations and prewarms Markdown/syntax caches off the main thread for active
    /// sidebar threads so first-time switches hydrate from RAM and warm render caches with zero synchronous stalls.
    func scheduleLocalSQLiteMessagePrewarm() {
        let now = Date()
        if isCodeScrolling {
            return
        }
        if let last = lastSQLitePrewarmAt, now.timeIntervalSince(last) < 2.0 {
            return
        }
        let prioritized = listedCodeThreads.filter { !$0.isSnoozed } + listedCodeThreads.filter(\.isSnoozed)
        let candidateIds = prioritized
            .prefix(Self.maxPrewarmedCodeMessageThreads)
            .map(\.id)
            .filter { id in
                (codeMessagesByThread[id]?.isEmpty ?? true)
                    && prewarmedCodeMessagesByThread[id] == nil
            }
        guard !candidateIds.isEmpty else { return }
        lastSQLitePrewarmAt = now
        let store = self.store
        let singleThreadCap = Self.maxSinglePrewarmThreadBytes
        let totalBudgetCap = Self.maxPrewarmedCodeMessageBytes
        localSQLitePrewarmTask?.cancel()
        localSQLitePrewarmTask = Task(priority: .utility) { [weak self] in
            // Yield briefly so the launch frame paints first.
            try? await Task.sleep(for: .milliseconds(150))
            let decoded: [String: (messages: [CodeMessage], bytes: Int)] = await Task.detached(priority: .utility) {
                var result: [String: (messages: [CodeMessage], bytes: Int)] = [:]
                result.reserveCapacity(candidateIds.count)
                var prewarmedMarkdownCount = 0
                var cumulativeBytes = 0
                for id in candidateIds {
                    if Task.isCancelled { break }
                    if cumulativeBytes >= totalBudgetCap { break }
                    if let cached = try? store.cachedCodeMessages(threadId: id), !cached.isEmpty {
                        let estimatedBytes = cached.reduce(0) { $0 + $1.estimatedMemoryBytes }
                        guard estimatedBytes <= singleThreadCap else { continue }
                        if !result.isEmpty, cumulativeBytes + estimatedBytes > totalBudgetCap {
                            continue
                        }
                        result[id] = (cached, estimatedBytes)
                        cumulativeBytes += estimatedBytes
                        if prewarmedMarkdownCount < 8 {
                            MorphMarkdownText.prewarm(messages: cached, tailLimit: 16, linkFiles: true)
                            prewarmedMarkdownCount += 1
                        }
                    }
                }
                return result
            }.value
            guard !Task.isCancelled, let self else { return }
            for id in candidateIds {
                guard let entry = decoded[id],
                      (self.codeMessagesByThread[id]?.isEmpty ?? true),
                      !self.pendingDeletedCodeThreadIds.contains(id),
                      self.codeThreadsById[id] != nil else {
                    continue
                }
                self.storePrewarmedCodeMessages(entry.messages, for: id, precomputedBytes: entry.bytes)
            }
        }
    }

    /// Records a thread as recently viewed and evicts cold inactive threads from RAM by both thread count
    /// and estimated byte budget (they remain in SQLite WAL / bridge).
    func touchCodeMessageCache(threadId: String) {
        codeMessageAccessOrder.removeAll { $0 == threadId }
        codeMessageAccessOrder.append(threadId)
        var totalBytes = codeMessageBytesByThread.values.reduce(0, +)
        guard codeMessagesByThread.count > Self.maxInMemoryCodeMessageThreads
                || totalBytes > Self.maxInMemoryCodeMessageBytes else { return }
        var idx = 0
        var hydratedMetadataEvicted = false
        while (codeMessagesByThread.count > Self.maxInMemoryCodeMessageThreads
               || totalBytes > Self.maxInMemoryCodeMessageBytes),
              idx < codeMessageAccessOrder.count {
            let candidate = codeMessageAccessOrder[idx]
            if candidate == threadId
                || candidate == selectedCodeThreadId
                || codeLiveRuns[candidate] != nil {
                idx += 1
                continue
            }
            if let removedBytes = codeMessageBytesByThread[candidate] {
                totalBytes -= removedBytes
            }
            setCodeMessages(nil, for: candidate)
            codeMediaRevisionByThread.removeValue(forKey: candidate)
            codeSyncedMessageThreadIds.remove(candidate)
            codeThreadTotalCountByThread.removeValue(forKey: candidate)
            codeThreadOmittedOlderCountByThread.removeValue(forKey: candidate)
            if hydratedCodeArtifactsByThread.removeValue(forKey: candidate) != nil {
                hydratedMetadataEvicted = true
            }
            if hydratedCodeApprovalsByThread.removeValue(forKey: candidate) != nil {
                hydratedMetadataEvicted = true
            }
            codeMessageAccessOrder.remove(at: idx)
        }
        if hydratedMetadataEvicted {
            rebuildCodeCaches()
        }
    }

    /// Populates `codeMessagesByThread[threadId]` from the prewarmed RAM buffer immediately when warm, or schedules
    /// off-`@MainActor` SQLite hydration via `hydrateCachedCodeMessagesAsyncIfNeeded` so `@MainActor` never blocks
    /// on multi-MB JSON decoding.
    public func hydrateCachedCodeMessagesIfNeeded(threadId: String) {
        if codeMessagesByThread[threadId]?.isEmpty ?? true {
            if let prewarmed = removePrewarmedCodeMessages(for: threadId), !prewarmed.isEmpty {
                setCodeMessages(prewarmed, for: threadId)
                for msg in prewarmed {
                    if let blocks = msg.blocks, !blocks.isEmpty {
                        syncSubagentTabMeta(from: blocks, parentThreadId: threadId)
                    }
                }
                if codeMessageLoadErrorByThread[threadId] != nil {
                    codeMessageLoadErrorByThread.removeValue(forKey: threadId)
                }
            } else {
                Task { [weak self] in
                    await self?.hydrateCachedCodeMessagesAsyncIfNeeded(threadId: threadId)
                }
            }
        } else {
            removePrewarmedCodeMessages(for: threadId)
        }
        if codeMessagesByThread[threadId] != nil {
            touchCodeMessageCache(threadId: threadId)
        }
    }

    /// Hydrates cached messages (off `@MainActor` when reading cold SQLite rows) and refreshes the latest page.
    public func hydrateAndLoadCodeMessages(threadId: String) async {
        await hydrateCachedCodeMessagesAsyncIfNeeded(threadId: threadId)
        await loadCodeMessages(threadId: threadId, force: false)
    }

    func hydrateCachedCodeMessagesAsyncIfNeeded(threadId: String) async {
        guard !pendingDeletedCodeThreadIds.contains(threadId) else { return }
        if !(codeMessagesByThread[threadId]?.isEmpty ?? true) {
            removePrewarmedCodeMessages(for: threadId)
            touchCodeMessageCache(threadId: threadId)
            return
        }
        if let prewarmed = removePrewarmedCodeMessages(for: threadId), !prewarmed.isEmpty {
            setCodeMessages(prewarmed, for: threadId)
            for msg in prewarmed {
                if let blocks = msg.blocks, !blocks.isEmpty {
                    syncSubagentTabMeta(from: blocks, parentThreadId: threadId)
                }
            }
            if codeMessageLoadErrorByThread[threadId] != nil {
                codeMessageLoadErrorByThread.removeValue(forKey: threadId)
            }
            touchCodeMessageCache(threadId: threadId)
            return
        }
        let store = self.store
        let mutGen = codeMessageMutationSeq[threadId] ?? 0
        let cached: (messages: [CodeMessage], bytes: Int)? = await Task.detached(priority: .userInitiated) {
            guard let msgs = try? store.cachedCodeMessages(threadId: threadId), !msgs.isEmpty else {
                return nil
            }
            MorphMarkdownText.prewarm(messages: msgs, tailLimit: 12, linkFiles: true)
            let bytes = msgs.reduce(0) { $0 + $1.estimatedMemoryBytes }
            return (msgs, bytes)
        }.value
        guard !Task.isCancelled,
              !pendingDeletedCodeThreadIds.contains(threadId),
              (codeMessageMutationSeq[threadId] ?? 0) == mutGen,
              codeMessagesByThread[threadId]?.isEmpty ?? true,
              let cached,
              !cached.messages.isEmpty else {
            return
        }
        setCodeMessages(cached.messages, for: threadId, precomputedBytes: cached.bytes)
        for msg in cached.messages {
            if let blocks = msg.blocks, !blocks.isEmpty {
                syncSubagentTabMeta(from: blocks, parentThreadId: threadId)
            }
        }
        if codeMessageLoadErrorByThread[threadId] != nil {
            codeMessageLoadErrorByThread.removeValue(forKey: threadId)
        }
        touchCodeMessageCache(threadId: threadId)
    }

    public func loadCodeMessages(threadId: String, force: Bool = true) async {
        await hydrateCachedCodeMessagesAsyncIfNeeded(threadId: threadId)
        if !force, let existingTask = codeMessageLoadTasks[threadId] {
            await existingTask.value
            return
        }
        codeMessageLoadTasks[threadId]?.cancel()
        let seq = (codeMessageLoadSeq[threadId] ?? 0) + 1
        codeMessageLoadSeq[threadId] = seq
        let isLocal = isLocalCodeThread(threadId)
        let mutGen = codeMessageMutationSeq[threadId] ?? 0
        let runAtLoadStart = codeLiveRuns[threadId]
        let hasCachedMessages = !(codeMessagesByThread[threadId]?.isEmpty ?? true)
        let delayedLoadingTask: Task<Void, Never>?
        if hasCachedMessages {
            // When cached messages are already on screen, delay publishing the loading flag until the inline
            // sync pill would actually appear (180 ms) so fast local bridge refreshes cause zero `@Observable` churn.
            delayedLoadingTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled,
                      let self,
                      self.codeMessageLoadSeq[threadId] == seq else { return }
                self.setCodeThreadLoadingMessages(true, for: threadId)
            }
        } else {
            delayedLoadingTask = nil
            setCodeThreadLoadingMessages(true, for: threadId)
        }
        if codeMessageLoadErrorByThread[threadId] != nil {
            codeMessageLoadErrorByThread.removeValue(forKey: threadId)
        }
        let task = Task { [weak self] in
            guard let self else {
                delayedLoadingTask?.cancel()
                return
            }
            defer {
                delayedLoadingTask?.cancel()
                if self.codeMessageLoadSeq[threadId] == seq {
                    self.setCodeThreadLoadingMessages(false, for: threadId)
                    self.codeMessageLoadTasks[threadId] = nil
                }
            }
            do {
                let transport = try await self.codeTransport(local: isLocal)
                let existingBefore = self.codeMessagesByThread[threadId] ?? []
                let knownThread = self.codeThread(id: threadId)
                let syncedRev = self.codeSyncedMessageVersions[threadId]?.revision
                let allowDelta = CodeMessagePagination.shouldAllowDeltaFetch(
                    force: force,
                    existingCount: existingBefore.count,
                    knownOmittedOlderCount: self.codeThreadOmittedOlderCountByThread[threadId],
                    threadMessageRevision: knownThread?.messageRevision,
                    syncedMessageRevision: syncedRev
                )
                let afterId = allowDelta ? existingBefore.last?.id : nil
                let condResult = try await transport.fetchCodeMessagesPageIfModified(
                    threadId: threadId,
                    before: nil,
                    limit: 80,
                    after: afterId
                )
                guard !Task.isCancelled,
                      !self.pendingDeletedCodeThreadIds.contains(threadId),
                      (self.codeMessageMutationSeq[threadId] ?? 0) == mutGen,
                      seq >= (self.codeMessageAppliedSeq[threadId] ?? 0) else { return }

                var res: CodeMessagesDeltaResponse
                switch condResult {
                case .notModified:
                    if !(self.codeMessagesByThread[threadId]?.isEmpty ?? true) {
                        self.codeMessageAppliedSeq[threadId] = seq
                        if force && hasCachedMessages {
                            self.codeMediaRevisionByThread[threadId, default: 0] &+= 1
                        }
                        self.removePrewarmedCodeMessages(for: threadId)
                        if !self.codeSyncedMessageThreadIds.contains(threadId) {
                            self.codeSyncedMessageThreadIds.insert(threadId)
                        }
                        if let knownThread {
                            self.codeSyncedMessageVersions[threadId] = knownThread.messageVersion
                        }
                        if let run = self.codeLiveRuns[threadId], run === runAtLoadStart, run.isExternallyAttached {
                            run.hasSyncedAttachedTurnPrompt = true
                            if run.submittedMessageId == nil,
                               let last = self.codeMessagesByThread[threadId]?.last,
                               last.role == "user" {
                                run.submittedMessageId = last.id
                            }
                        }
                        self.touchCodeMessageCache(threadId: threadId)
                        if self.codeMessageLoadErrorByThread[threadId] != nil {
                            self.codeMessageLoadErrorByThread.removeValue(forKey: threadId)
                        }
                        return
                    }
                    // Memory had no messages despite transport ETag hit (e.g. after LRU eviction); fetch full page.
                    let full = try await transport.fetchCodeMessagesPage(threadId: threadId, before: nil, limit: 80)
                    guard !Task.isCancelled,
                          !self.pendingDeletedCodeThreadIds.contains(threadId),
                          (self.codeMessageMutationSeq[threadId] ?? 0) == mutGen,
                          seq >= (self.codeMessageAppliedSeq[threadId] ?? 0) else { return }
                    res = CodeMessagesDeltaResponse(
                        thread: full.thread,
                        messages: full.messages,
                        artifacts: full.artifacts,
                        approvals: full.approvals,
                        hasMore: full.hasMore,
                        totalCount: full.totalCount,
                        cursorInvalidated: full.cursorInvalidated,
                        isDelta: false
                    )
                case .modified(let modified):
                    res = modified
                }

                let existing = self.codeMessagesByThread[threadId] ?? []
                let existingHasMore = self.codeThreadHasMoreByThread[threadId]
                var forceReplaceFullPage = false
                if res.isDelta {
                    let previewMergedCount = Self.mergeDeltaCodeMessages(existing: existing, delta: res.messages).messages.count
                    if !CodeMessagePagination.isDeltaResultConsistent(
                        mergedCount: previewMergedCount,
                        omittedOlderCount: self.codeThreadOmittedOlderCountByThread[threadId],
                        serverTotalCount: res.totalCount
                    ) {
                        // A message was missed before `afterId` (e.g. remote user message skipped before reply).
                        // Recover cleanly with a full latest page.
                        let full = try await transport.fetchCodeMessagesPage(threadId: threadId, before: nil, limit: 80)
                        guard !Task.isCancelled,
                              !self.pendingDeletedCodeThreadIds.contains(threadId),
                              (self.codeMessageMutationSeq[threadId] ?? 0) == mutGen,
                              seq >= (self.codeMessageAppliedSeq[threadId] ?? 0) else { return }
                        res = CodeMessagesDeltaResponse(
                            thread: full.thread,
                            messages: full.messages,
                            artifacts: full.artifacts,
                            approvals: full.approvals,
                            hasMore: full.hasMore,
                            totalCount: full.totalCount,
                            cursorInvalidated: full.cursorInvalidated,
                            isDelta: false
                        )
                        forceReplaceFullPage = true
                    }
                }
                let latest = res.messages
                let latestHasMore = res.hasMore ?? false
                let latestTotalCount = res.totalCount
                let resolvedThread = res.thread ?? knownThread
                let revisionChanged = forceReplaceFullPage
                    || self.codeSyncedMessageVersions[threadId]?.revision != resolvedThread?.messageRevision
                let isDelta = res.isDelta
                let (mergedMessages, mergedHasMore, mergedTotalCount, messagesChanged, estimatedBytes) = await Task.detached(priority: .userInitiated) {
                    if isDelta {
                        let (nextMsgs, changed) = Self.mergeDeltaCodeMessages(existing: existing, delta: latest)
                        if changed {
                            MorphMarkdownText.prewarm(messages: nextMsgs, tailLimit: 12, linkFiles: true)
                        }
                        let bytes = nextMsgs.reduce(0) { $0 + $1.estimatedMemoryBytes }
                        return (nextMsgs, existingHasMore ?? false, latestTotalCount ?? nextMsgs.count, changed, bytes)
                    }
                    let merged = CodeMessagePagination.mergeLatestPage(
                        existing: existing,
                        existingHasMore: existingHasMore,
                        latest: latest,
                        latestHasMore: latestHasMore,
                        latestTotalCount: latestTotalCount,
                        messageRevisionChanged: revisionChanged
                    )
                    let changed = existing != merged.messages
                    if changed {
                        MorphMarkdownText.prewarm(messages: merged.messages, tailLimit: 12, linkFiles: true)
                    }
                    let bytes = merged.messages.reduce(0) { $0 + $1.estimatedMemoryBytes }
                    return (merged.messages, merged.hasMore, merged.totalCount, changed, bytes)
                }.value
                guard !Task.isCancelled,
                      !self.pendingDeletedCodeThreadIds.contains(threadId),
                      (self.codeMessageMutationSeq[threadId] ?? 0) == mutGen,
                      seq >= (self.codeMessageAppliedSeq[threadId] ?? 0) else { return }
                self.codeMessageAppliedSeq[threadId] = seq
                if messagesChanged || self.codeMessagesByThread[threadId] == nil {
                    self.setCodeMessages(mergedMessages, for: threadId, precomputedBytes: estimatedBytes)
                }
                if let run = self.codeLiveRuns[threadId], run === runAtLoadStart, run.isExternallyAttached {
                    run.hasSyncedAttachedTurnPrompt = true
                    if run.submittedMessageId == nil,
                       let last = mergedMessages.last,
                       last.role == "user" {
                        run.submittedMessageId = last.id
                    }
                }
                for msg in (isDelta ? latest : mergedMessages) {
                    if let blocks = msg.blocks, !blocks.isEmpty {
                        self.syncSubagentTabMeta(from: blocks, parentThreadId: threadId)
                    }
                }
                if force && hasCachedMessages {
                    self.codeMediaRevisionByThread[threadId, default: 0] &+= 1
                }
                self.removePrewarmedCodeMessages(for: threadId)
                var hydratedMetadataChanged = false
                if !res.artifacts.isEmpty && self.hydratedCodeArtifactsByThread[threadId] != res.artifacts {
                    self.hydratedCodeArtifactsByThread[threadId] = res.artifacts
                    hydratedMetadataChanged = true
                }
                if let threadApprovals = res.approvals,
                   (self.hydratedCodeApprovalsByThread[threadId] ?? []) != threadApprovals {
                    self.hydratedCodeApprovalsByThread[threadId] = threadApprovals
                    hydratedMetadataChanged = true
                }
                if hydratedMetadataChanged {
                    self.rebuildCodeCaches()
                }
                if !self.codeSyncedMessageThreadIds.contains(threadId) {
                    self.codeSyncedMessageThreadIds.insert(threadId)
                }
                if let resolvedThread {
                    self.codeSyncedMessageVersions[threadId] = resolvedThread.messageVersion
                }
                self.touchCodeMessageCache(threadId: threadId)
                if self.codeMessageLoadErrorByThread[threadId] != nil {
                    self.codeMessageLoadErrorByThread.removeValue(forKey: threadId)
                }
                if self.codeThreadHasMoreByThread[threadId] != mergedHasMore {
                    self.codeThreadHasMoreByThread[threadId] = mergedHasMore
                }
                if self.codeThreadTotalCountByThread[threadId] != mergedTotalCount {
                    self.codeThreadTotalCountByThread[threadId] = mergedTotalCount
                }
                if !isDelta {
                    self.codeThreadOmittedOlderCountByThread[threadId] = max(0, mergedTotalCount - mergedMessages.count)
                }
                if let fetchedThread = res.thread {
                    if fetchedThread.isSubagent {
                        if isLocal {
                            self.localThreadIds.insert(fetchedThread.id)
                        }
                        if self.codeSubagentThreadsById[fetchedThread.id] != fetchedThread {
                            self.codeSubagentThreadsById[fetchedThread.id] = fetchedThread
                        }
                        self.syncSubagentTabMeta(forSubagentThread: fetchedThread)
                    } else {
                        self.reconcileLoadedCodeThread(fetchedThread, isLocal: isLocal)
                    }
                }
                if messagesChanged {
                    self.store.cacheCodeMessagesAsync(mergedMessages, threadId: threadId)
                }
            } catch is CancellationError {
                // Superseded by a newer load for the same thread.
            } catch let urlError as URLError where urlError.code == .cancelled {
                // Superseded by a newer load for the same thread.
            } catch {
                // Keep any cached conversation on screen; record the failure only when nothing is loaded yet.
                if !self.pendingDeletedCodeThreadIds.contains(threadId),
                   self.codeMessageLoadSeq[threadId] == seq,
                   (self.codeMessagesByThread[threadId]?.isEmpty ?? true) {
                    self.codeMessageLoadErrorByThread[threadId] = error.localizedDescription
                }
            }
        }
        codeMessageLoadTasks[threadId] = task
        await task.value
    }

    /// Reconciles thread metadata piggybacked on `/messages` while preserving archive state and active overlays.
    func reconcileLoadedCodeThread(_ fetched: CodeThread, isLocal: Bool) {
        guard !pendingDeletedCodeThreadIds.contains(fetched.id) else { return }
        let existing = localCodeState?.threads.first(where: { $0.id == fetched.id })
        guard let existing else { return }
        let merge = CodeThreadStreamMergePolicy.mergeStreamThread(
            incoming: fetched,
            existing: existing,
            eventType: "messages"
        )
        var merged = merge.thread
        if isPendingReadThread(merged.id, isLocal: isLocal) && merged.unreadCount > 0 {
            merged.unreadCount = 0
        }
        if isPendingReviewDismissThread(merged.id, isLocal: isLocal) && merged.isNeedsReview {
            merged.reviewRequestedAt = nil
            merged.reviewReason = nil
            merged.reviewScheduleId = nil
            merged.reviewRunId = nil
        }
        if let overlay = pendingThreadFieldOverlays[merged.id],
           overlay.isLocal == isLocal {
            if overlay.inFlightCount > 0 || lastAppliedLocalSnapshotStartSeq < overlay.minSnapshotSeq {
                overlay.apply(to: &merged)
            }
        }
        if merged.usage == nil {
            merged.usage = existing.usage ?? codeThreadUsage[merged.id]
        }
        guard merged != existing else { return }
        applyThreadUpdateInMemory(merged, isLocal: isLocal, insertIfMissing: false)
    }

    nonisolated static func mergeDeltaCodeMessages(
        existing: [CodeMessage],
        delta: [CodeMessage]
    ) -> (messages: [CodeMessage], changed: Bool) {
        guard !delta.isEmpty else { return (existing, false) }
        var merged = existing
        var indexById: [String: Int] = [:]
        indexById.reserveCapacity(existing.count)
        for (idx, msg) in existing.enumerated() {
            indexById[msg.id] = idx
        }
        var changed = false
        for msg in delta {
            if let existingIdx = indexById[msg.id] {
                if merged[existingIdx] != msg {
                    merged[existingIdx] = msg
                    changed = true
                }
            } else {
                indexById[msg.id] = merged.count
                merged.append(msg)
                changed = true
            }
        }
        return (merged, changed)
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

    /// Lets the member pick a folder to add as a project, then opens the new-thread screen in it. A Mac picks it in
    /// the file panel, opened in the folder that holds the newest project folder on this Mac. A phone or iPad picks it
    /// among the Mac's folders.
    public func pickCodeFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L("Add as Project")
        let newestProject = codeFolderProjects.max { $0.createdAt < $1.createdAt }
        if let newestProject {
            panel.directoryURL = URL(fileURLWithPath: newestProject.workspacePath).deletingLastPathComponent()
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await addCodeProject(folder: url.path) }
    }

    public func deleteCodeProject(id: String) async {
        let isLocal = isLocalCodeProject(id)
        do {
            try await codeTransport(local: isLocal).deleteCodeProject(id: id)
        } catch SyncError.httpStatus(404, _) {
            // Deleted already, on another device: it leaves the list all the same.
        } catch {
            showError(L("Couldn't delete project. %@", error.localizedDescription))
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

    /// Default mode for a new thread in a project: on iOS when Mac is offline and the project has a GitHub repo,
    /// defaults to `.cloud` so the user can start immediately without hitting an offline Mac error. Otherwise the
    /// way the member picked last wins when the project offers it (MR-0004), then the project's
    /// `defaultThreadEnvMode` (from its settings or `morph.json`) when it is one of the choices.
    func defaultCodeNewThreadMode(projectId: String?) -> CodeNewThreadMode {
        let choices = codeNewThreadChoices(projectId: projectId)
        let configured = projectId.flatMap { projectId in
            codeProjectConfigByProject[projectId]?.defaultThreadEnvMode
                ?? codeProjects.first(where: { $0.id == projectId })?.defaultThreadEnvMode
        }
        return CodeNewThreadMode.preferred(choices: choices, remembered: codeLastNewThreadMode, configured: configured)
    }

    /// Opens the new-thread screen for a folder project, set to the first way of working that fits, or with no
    /// project while the member has none.
    public func startNewCodeThread(projectId: String?) {
        let previous = currentCodeLocation
        clearOpenCodeThreadSelection(defaultProjectId: projectId, openThreadsDestination: true)
        if let currentCodeLocation { codeThreadHistory.visit(currentCodeLocation, from: previous) }
        focusCodeComposer()
    }

    /// Reveal the main conversation before moving keyboard input away from Find or the full-width panel.
    func focusCodeComposer() {
        guard appMode == .code, codeDestination == .threads else { return }
        if isCodeInspectorFullView { toggleCodeInspectorFullView() }
        isCodeThreadFindPresented = false
        codeComposerFocusRequest &+= 1
    }

    /// Leaves no Code thread open and resets the composer to the empty new-thread screen. When
    /// `openThreadsDestination` is false (such as archiving a thread while viewing 예약됨), keeps the current
    /// `codeDestination` intact.
    private func clearOpenCodeThreadSelection(defaultProjectId: String?, openThreadsDestination: Bool) {
        saveCurrentCodeDraft()
        if openThreadsDestination {
            codeDestination = .threads
        }
        selectedCodeThreadId = nil
        pendingDraftCodeRun = nil
        keptUnreadThreadId = nil
        inlineReviewScheduledThreadId = nil
        isCodeThreadFindPresented = false
        let mode = defaultCodeNewThreadMode(projectId: defaultProjectId)
        codeNewThread = CodeNewThreadDraft(projectId: defaultProjectId, mode: mode, followsDefaultMode: true)
        codeNewThreadBaseBranch = nil
        selectedCodeTarget = mode.target
        selectedCodeAccessMode = codeDefaultAccessMode
        selectedCodeModel = codeComposerDefaults.defaultModel
        selectedCodeEffort = preferredCodeEffort(for: codeComposerDefaults.defaultModel)
        restoreCurrentCodeDraft()
        clearCodeComposerReferences()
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
        draft.followsDefaultMode = false
        codeNewThread = draft
        selectedCodeTarget = mode.target
        // The next new thread starts the same way (MR-0004).
        codeLastNewThreadMode = mode
    }

    /// Works the new-thread screen's default way out again once a project's git status arrives: a remembered or
    /// configured New worktree is only offered after the folder is known to be a git repository. A way the member
    /// or a device switch set stays as it is.
    func reapplyDefaultCodeNewThreadMode(projectId: String) {
        guard var draft = codeNewThread, draft.followsDefaultMode, draft.projectId == projectId,
              selectedCodeThreadId == nil else { return }
        let mode = defaultCodeNewThreadMode(projectId: projectId)
        guard mode != draft.mode else { return }
        draft.mode = mode
        codeNewThread = draft
        selectedCodeTarget = mode.target
    }

    /// Recomputes `codeFolderProjects` from `codeProjects`, `codeListedProjectIds`, and `codeProjectOrder`.
    private func updateCodeFolderProjectsList() {
        let folders = codeProjects.filter { codeListedProjectIds[$0.id] == $0.id }
        if assignIfChanged(\.codeFolderProjects, CodeProject.ordered(folders, savedIds: codeProjectOrder)) {
            codeProjectsVersion &+= 1
        }
    }

    func rebuildCodeFolderProjects() {
        updateCodeFolderProjectsList()
        rebuildCodeCatalogIndex()
    }

    /// Reorders a project folder via drag-and-drop and persists the fixed order locally.
    public func reorderCodeProject(moving sourceId: String, to targetId: String) {
        let currentIds = codeFolderProjects.map(\.id)
        let updated = CodeProject.reorderedIds(current: currentIds, moving: sourceId, to: targetId)
        guard updated != currentIds else { return }
        codeProjectOrder = updated
    }

    /// Moves a project folder to a specific boundary slot (`0...codeFolderProjects.count`) and persists the order.
    public func reorderCodeProject(moving sourceId: String, toInsertionIndex insertionIndex: Int) {
        let currentIds = codeFolderProjects.map(\.id)
        let updated = CodeProject.reorderedIds(current: currentIds, moving: sourceId, toInsertionIndex: insertionIndex)
        guard updated != currentIds else { return }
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

    /// Resolves the active folder icon & color for a project (custom override → default folder).
    public func codeProjectAppearance(for project: CodeProject?) -> CodeProjectAppearance {
        let folderId = project.map { codeListedProjectIds[$0.id] ?? $0.id }
        let custom = folderId.flatMap { codeProjectAppearances[$0] }
            ?? project.flatMap { codeProjectAppearances[$0.id] }
        let canonicalProject = folderId.flatMap { codeCatalogIndex.project(id: $0) } ?? project
        return CodeProjectAppearance.resolve(for: canonicalProject, custom: custom)
    }

    /// Resolves the active folder icon & color for a thread's project ID, honoring paired Mac/Cloud folder grouping.
    public func codeProjectAppearance(forProjectId projectId: String) -> CodeProjectAppearance {
        let folderId = codeListedProjectIds[projectId] ?? projectId
        let project = codeCatalogIndex.project(id: folderId) ?? codeCatalogIndex.project(id: projectId)
        let custom = codeProjectAppearances[folderId] ?? codeProjectAppearances[projectId]
        return CodeProjectAppearance.resolve(for: project, custom: custom)
    }

    /// Whether the project has a saved customization that differs from the default folder.
    public func isCodeProjectAppearanceCustomized(for project: CodeProject) -> Bool {
        let folderId = codeListedProjectIds[project.id] ?? project.id
        let custom = codeProjectAppearances[folderId] ?? codeProjectAppearances[project.id]
        let canonicalProject = codeCatalogIndex.project(id: folderId) ?? project
        return CodeProjectAppearance.isCustomized(for: canonicalProject, custom: custom)
    }

    /// Saves a custom icon & color for a project folder, removing the override when it matches the default folder.
    public func setCodeProjectAppearance(_ appearance: CodeProjectAppearance, for project: CodeProject) {
        let folderId = codeListedProjectIds[project.id] ?? project.id
        let canonicalProject = codeCatalogIndex.project(id: folderId) ?? project
        if appearance == CodeProjectAppearance.defaultAppearance(for: canonicalProject) {
            codeProjectAppearances.removeValue(forKey: folderId)
            if folderId != project.id {
                codeProjectAppearances.removeValue(forKey: project.id)
            }
        } else {
            codeProjectAppearances[folderId] = appearance
        }
    }

    /// Restores a project folder to the default monochrome folder icon.
    public func resetCodeProjectAppearance(for project: CodeProject) {
        let folderId = codeListedProjectIds[project.id] ?? project.id
        codeProjectAppearances.removeValue(forKey: folderId)
        if folderId != project.id {
            codeProjectAppearances.removeValue(forKey: project.id)
        }
    }

    /// Makes the thread the new-thread screen describes and opens it. It returns nil after telling the member why
    /// it could not, or while the thread is still being made.
    func createDraftedCodeThread(_ draft: CodeNewThreadDraft, idempotencyKey: String? = nil) async -> CodeThread? {
        guard !isCreatingDraftedThread else { return nil }
        isCreatingDraftedThread = true
        defer { isCreatingDraftedThread = false }
        guard let projectId = draft.projectId else {
            showError(L("Couldn't start thread. Add a folder as a project first."))
            return nil
        }
        let resolvedMode = draft.mode == .cloud ? .local : draft.mode
        do {
            let thread = try await createProjectThread(
                projectId: projectId, mode: resolvedMode, model: selectedCodeModel, access: selectedCodeAccessMode,
                effort: selectedCodeEffort, baseBranch: codeNewThreadBaseBranch, idempotencyKey: idempotencyKey
            )
            applyThreadUpdateInMemory(thread, isLocal: true)
            codeSyncedMessageThreadIds.insert(thread.id)
            migrateCodeInspectorState(fromNewThreadTo: thread.id)
            codeThreadHistory.finishDraft()
            codeNewThread = nil
            selectedCodeThreadId = thread.id
            didUserSelectCodeThread = true
            return thread
        } catch {
            showError(L("Couldn't start thread. %@", error.localizedDescription))
            return nil
        }
    }

    /// Create without borrowing or mutating an open composer's draft, model or access mode.
    func createProjectThread(
        projectId: String, mode: CodeNewThreadMode, model: String, access: CodeAccessMode,
        effort: CodeReasoningEffort, baseBranch: String?, idempotencyKey: String?
    ) async throws -> CodeThread {
        let resolvedMode = mode == .cloud ? .local : mode
        return try await codeTransport(local: true).createCodeThread(
            projectId: projectId, title: L("New Thread"), model: model, executionTarget: .local,
            accessMode: access, reasoningEffort: effort, worktree: resolvedMode == .worktree,
            baseBranch: resolvedMode == .worktree ? baseBranch : nil, titleStyle: codeTitleStyle,
            titleFormat: codeTitleFormat, idempotencyKey: idempotencyKey
        )
    }

    /// Deletes a thread on its server and takes it off this device. A side chat says so in its own words, and a
    /// `quiet` deletion, such as of a side chat nothing was asked in, says nothing.
    public func deleteCodeThread(id: String, quiet: Bool = false) async {
        let isLocal = isLocalCodeThread(id)
        let isSideChat = codeThreads.first { $0.id == id }?.isSideChat == true
        pendingDeletedInFlightIds.insert(id)
        pendingDeletedCodeThreadIds.insert(id)
        pendingDeletedCompletedAt.removeValue(forKey: id)
        rebuildCodeCaches()
        endCodeRun(id)
        do {
            try await codeTransport(local: isLocal).deleteCodeThread(id: id)
        } catch SyncError.httpStatus(404, _) {
            // Deleted already: remove from local state.
        } catch {
            pendingDeletedInFlightIds.remove(id)
            pendingDeletedCodeThreadIds.remove(id)
            rebuildCodeCaches()
            attachRunningCodeThreads()
            if !quiet {
                showError(isSideChat
                    ? L("Couldn't delete the side chat. %@", error.localizedDescription)
                    : L("Couldn't delete thread. %@", error.localizedDescription))
            }
            return
        }
        pendingDeletedInFlightIds.remove(id)
        codeWorkspaceSnapshotSeq &+= 1
        pendingDeletedCompletedAt[id] = (isLocal: isLocal, seq: codeWorkspaceSnapshotSeq, date: Date())
        removeDeletedCodeThread(id, isLocal: isLocal)
        if !quiet {
            showInfo(isSideChat ? L("Deleted the side chat.") : L("Deleted thread."))
        }
        await refreshCodeState()
    }

    /// Takes a deleted thread off this device: what it keeps of the thread, and the thread's line in the list.
    func removeDeletedCodeThread(_ id: String, isLocal: Bool) {
        forgetCodeThread(id)
        localCodeState = localCodeState?.removingThread(id)
    }

    /// Drops what this device keeps of a deleted thread: its turn, its conversation, and its place on screen.
    func forgetCodeThread(_ id: String) {
        let wasLocal = isLocalCodeThread(id)
        codeMessageLoadTasks.removeValue(forKey: id)?.cancel()
        codeMessageMutationSeq[id, default: 0] &+= 1
        pendingDeletedCodeThreadIds.insert(id)
        if !pendingDeletedInFlightIds.contains(id) && pendingDeletedCompletedAt[id] == nil {
            codeWorkspaceSnapshotSeq &+= 1
            pendingDeletedCompletedAt[id] = (isLocal: wasLocal, seq: codeWorkspaceSnapshotSeq, date: Date())
        }
        endCodeRun(id)
        setCodeMessages(nil, for: id)
        removePrewarmedCodeMessages(for: id)
        hydratedCodeArtifactsByThread.removeValue(forKey: id)
        hydratedCodeApprovalsByThread.removeValue(forKey: id)
        codeMessageAccessOrder.removeAll { $0 == id }
        codeMessageLoadSeq.removeValue(forKey: id)
        codeMessageAppliedSeq.removeValue(forKey: id)
        setCodeThreadLoadingMessages(false, for: id)
        setCodeThreadLoadingOlder(false, for: id)
        codeThreadBoxes.removeValue(forKey: id)
        codeSubagentBoxes.removeValue(forKey: id)
        codeThreadsById.removeValue(forKey: id)
        pendingMinorLocalThreadUpdates.removeValue(forKey: id)
        codeScrollStateByThread.removeValue(forKey: id)
        codeScrollStateOrder.removeAll { $0 == id }
        codeSubagentMetaByThreadId.removeValue(forKey: id)
        codeThreadHasMoreByThread.removeValue(forKey: id)
        codeThreadTotalCountByThread.removeValue(forKey: id)
        codeThreadOmittedOlderCountByThread.removeValue(forKey: id)
        codeSyncedMessageThreadIds.remove(id)
        codeSyncedMessageVersions.removeValue(forKey: id)
        codeMessageLoadErrorByThread.removeValue(forKey: id)
        codeSwarmsByThreadId.removeValue(forKey: id)
        codeSwarmLoadSeq.removeValue(forKey: id)
        codeDraftsByKey.removeValue(forKey: CodeComposerDraftKey.thread(id))
        removeCodeInspectorState(forThreadId: id)
        store.forgetCodeThreadAsync(threadId: id)
        if selectedCodeThreadId == id {
            selectedCodeThreadId = nil
            restoreCurrentCodeDraft()
            clearCodeComposerReferences()
        }
        if keptUnreadThreadId == id {
            keptUnreadThreadId = nil
        }
        if stickyTriageThreadId == id {
            stickyTriageThreadId = nil
            stickyTriageStatus = nil
        }
        clearPendingRead(id: id)
        pendingReviewDismissEpoch[id, default: 0] &+= 1
        pendingReviewDismissThreadCounts.removeValue(forKey: id)
        pendingReviewDismissCompletedAt.removeValue(forKey: id)
        pendingThreadFieldOverlays.removeValue(forKey: id)
        if inlineReviewScheduledThreadId == id {
            inlineReviewScheduledThreadId = nil
        }
        if codeTurnErrorBanner?.threadId == id {
            codeTurnErrorBanner = nil
        }
    }

    // MARK: - Morph Code Scheduled Tasks

    /// The task 예약됨 shows: the one picked, or the first visible task.
    public var selectedCodeSchedule: CodeSchedule? {
        let schedules = visibleCodeSchedules
        return schedules.first { $0.id == selectedCodeScheduleId } ?? schedules.first
    }

    /// Whether a thread is a run of a routine task that still exists. Such threads live in 예약됨, and go back to their
    /// project's list once their task is deleted.
    public func isCodeScheduleRun(_ thread: CodeThread) -> Bool {
        guard let scheduleId = thread.scheduleId else { return false }
        return visibleRoutineCodeSchedules.contains { $0.id == scheduleId }
    }

    /// Whether 예약됨 is open: its list in the sidebar, with a task or one of the task's non-inline runs in the main area.
    /// Scheduled runs opened from the top arrival section remain inline inside the main sidebar until navigation moves.
    public var isCodeScheduledOpen: Bool {
        switch codeDestination {
        case .scheduled:
            return true
        case .threads:
            return selectedCodeThread.map {
                isCodeScheduleRun($0) && !$0.isNeedsReview && $0.id != inlineReviewScheduledThreadId
            } ?? false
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
        inlineReviewScheduledThreadId = nil
        if !isCodeScheduledOpen {
            codeThreadBeforeScheduled = selectedCodeThreadId
        }
        if let scheduleId {
            selectedCodeScheduleId = scheduleId
            selectedCodeWorkflowId = nil
        }
        codeDestination = .scheduled
        Task { await refreshCodeWorkflows() }
    }

    /// Leaves 예약됨 for the thread open before it, or the empty new-thread screen if none was open.
    public func closeCodeScheduled() async {
        let activeSchedules = activeCodeScheduleIds
        let previous = codeThreads.first {
            $0.id == codeThreadBeforeScheduled && $0.isActiveForTriage(activeScheduleIds: activeSchedules) && !isCodeScheduleRun($0)
        }
        if let thread = previous {
            await selectCodeThread(thread)
        } else {
            saveCurrentCodeDraft()
            selectedCodeThreadId = nil
            codeDestination = .threads
            restoreCurrentCodeDraft()
            clearCodeComposerReferences()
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
            if saved.isVisibleInScheduledList {
                selectedCodeScheduleId = saved.id
            }
            if saved.isOneShot, let next = MorphCodeScheduledView.runTime(saved.nextRunAt ?? saved.runAt) {
                showInfo(saved.enabled ? L("Scheduled. Next run: %@.", next) : L("Schedule saved. It's turned off and won't run."))
            } else {
                let when = CodeScheduleCadence.label(for: saved)
                showInfo(saved.enabled ? L("Runs %@.", when) : L("Schedule saved. It's turned off and won't run."))
            }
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
        guard codeSchedulesStartingRun.insert(schedule.id).inserted else { return }
        defer { codeSchedulesStartingRun.remove(schedule.id) }
        do {
            let res = try await codeTransport(local: isLocalCodeSchedule(schedule.id)).runCodeSchedule(id: schedule.id)
            await refreshCodeStateQuietly()
            switch res.run.status {
            case "started":
                if let tid = res.run.threadId, let thread = codeThread(id: tid) {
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

    /// Puts a thread away or brings it back into the list, then shows a notice with Undo. Archiving the open thread
    /// leaves no thread open rather than opening another in its place, and Undo opens it again.
    public func archiveCodeThread(id: String, archived: Bool) async {
        let started = ContinuousClock.now
        let wasSelected = selectedCodeThreadId == id
        guard await setCodeThreadArchived(id: id, archived: archived) else { return }
        var history = CodeArchiveUndo()
        if case .codeArchive(let live, let liveArchived)? = liveUndoAction, liveArchived == archived {
            history = live
        }
        history.record(id: id, at: started, reopen: archived && wasSelected && selectedCodeThreadId == nil)
        offerArchiveUndo(history, archived: archived)
    }

    private func offerArchiveUndo(_ history: CodeArchiveUndo, archived: Bool) {
        offerUndo(UndoNoticeText.codeArchive(count: 1, archived: archived), action: .codeArchive(history, archived: archived))
    }

    /// Puts a thread away or brings it back into the list. Unifies legacy `settledAt` with `archivedAt`:
    /// restoring clears both so the thread returns to the active sidebar immediately. It reports whether the server
    /// took the change.
    @discardableResult
    func setCodeThreadArchived(id: String, archived: Bool) async -> Bool {
        guard !pendingArchiveInFlightIds.contains(id),
              var thread = codeThread(id: id),
              thread.isEffectivelyArchived != archived else { return false }
        pendingArchiveInFlightIds.insert(id)
        defer { pendingArchiveInFlightIds.remove(id) }
        let isLocal = isLocalCodeThread(id)
        let previousArchivedAt = thread.archivedAt
        let previousSettledAt = thread.settledAt
        let nextArchivedAt = archived ? MorphPalette.isoString(from: Date()) : nil
        let nextSettledAt: String? = archived ? thread.settledAt : nil
        let overlayRev = beginThreadFieldOverlay(id: id, isLocal: isLocal) { overlay, rev in
            overlay.archivedAt = .set(nextArchivedAt, rev: rev)
            if !archived {
                overlay.settledAt = .set(nil, rev: rev)
            }
        }
        thread.archivedAt = nextArchivedAt
        thread.settledAt = nextSettledAt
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
        // Clear the open thread optimistically so archiving feels instant and a second shortcut press
        // during network latency cannot toggle the same thread back to unarchived.
        let clearedOpenSelection = archived && selectedCodeThreadId == id
        if clearedOpenSelection {
            let projectId = codeListedProjectIds[thread.projectId] ?? codeFolderProjects.first?.id
            clearOpenCodeThreadSelection(defaultProjectId: projectId, openThreadsDestination: false)
        }
        do {
            let updated = try await codeTransport(local: isLocal).archiveCodeThread(threadId: id, archived: archived)
            let supported = updated.isEffectivelyArchived == archived
            completeThreadFieldOverlay(
                id: id,
                rev: overlayRev,
                isLocal: isLocal,
                succeeded: supported
            )
            guard !pendingDeletedCodeThreadIds.contains(id) else {
                return false
            }
            applyThreadUpdateInMemory(updated, isLocal: isLocal, insertIfMissing: false)
            if !supported {
                if clearedOpenSelection, selectedCodeThreadId == nil {
                    selectedCodeThreadId = id
                    codeNewThread = nil
                    restoreCurrentCodeDraft()
                }
                rebuildCodeCaches()
                // A server from before archiving keeps the thread as it was.
                showError(isLocal
                    ? L("morphcode on this Mac doesn't support archiving threads. Please update morphcode.")
                    : L("Server doesn't support archiving threads."))
                return false
            }
        } catch {
            completeThreadFieldOverlay(
                id: id,
                rev: overlayRev,
                isLocal: isLocal,
                succeeded: false
            )
            rollbackCodeThread(id: id, isLocal: isLocal) { current in
                var copy = current
                copy.archivedAt = previousArchivedAt
                copy.settledAt = previousSettledAt
                return copy
            }
            if clearedOpenSelection,
               selectedCodeThreadId == nil,
               !pendingDeletedCodeThreadIds.contains(id) {
                selectedCodeThreadId = id
                codeNewThread = nil
                restoreCurrentCodeDraft()
            }
            rebuildCodeCaches()
            showError(archived
                ? L("Failed to archive thread: %@", error.localizedDescription)
                : L("Failed to restore thread: %@", error.localizedDescription))
            return false
        }
        return true
    }

    /// Renames a thread on its server with optimistic UI update and rollback on failure.
    public func renameCodeThread(id: String, title: String) async throws {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let isLocal = isLocalCodeThread(id)
        let previous = codeThread(id: id)
        let previousTitle = previous?.title
        let overlayRev = beginThreadFieldOverlay(id: id, isLocal: isLocal) { overlay, rev in
            overlay.title = .set(clean, rev: rev)
        }
        if let previous {
            applyThreadUpdateInMemory(previous.withOptimistic(title: clean), isLocal: isLocal)
        }
        do {
            let updated = try await codeTransport(local: isLocal).renameCodeThread(threadId: id, title: clean)
            completeThreadFieldOverlay(
                id: id,
                rev: overlayRev,
                isLocal: isLocal,
                succeeded: true
            )
            guard !pendingDeletedCodeThreadIds.contains(id) else {
                return
            }
            applyThreadUpdateInMemory(updated, isLocal: isLocal, insertIfMissing: false)
        } catch {
            completeThreadFieldOverlay(
                id: id,
                rev: overlayRev,
                isLocal: isLocal,
                succeeded: false
            )
            if let previousTitle {
                rollbackCodeThread(id: id, isLocal: isLocal) { current in
                    current.withOptimistic(title: previousTitle)
                }
            }
            rebuildCodeCaches()
            throw error
        }
    }

    /// Snoozes a thread until the given ISO-8601 timestamp (or wakes it when `until` is nil), with optimistic UI.
    /// A snooze shows a notice with Undo for `MorphUndoOffer.window` seconds.
    public func snoozeCodeThread(id: String, until: String?) async {
        guard var thread = codeThread(id: id) else { return }
        let isLocal = isLocalCodeThread(id)
        let previous = thread
        let hadLinkedSchedule = thread.isScheduleSnoozed
        let overlayRev = beginThreadFieldOverlay(id: id, isLocal: isLocal) { overlay, rev in
            overlay.snoozedUntil = .set(until, rev: rev)
            overlay.snoozedScheduleId = .set(nil, rev: rev)
            if until != nil {
                overlay.clearReviewRev = rev
            }
        }
        thread.snoozedUntil = until
        thread.snoozedScheduleId = nil
        if until != nil {
            thread.reviewRequestedAt = nil
            thread.reviewReason = nil
            thread.reviewScheduleId = nil
            thread.reviewRunId = nil
        }
        if until != nil, stickyTriageThreadId == id {
            stickyTriageThreadId = nil
            stickyTriageStatus = nil
        }
        if until != nil, inlineReviewScheduledThreadId == id {
            inlineReviewScheduledThreadId = nil
        }
        applyThreadUpdateInMemory(thread, isLocal: isLocal)
        do {
            let updated = try await codeTransport(local: isLocal).snoozeCodeThread(threadId: id, until: until)
            completeThreadFieldOverlay(
                id: id,
                rev: overlayRev,
                isLocal: isLocal,
                succeeded: true
            )
            guard !pendingDeletedCodeThreadIds.contains(id) else {
                return
            }
            applyThreadUpdateInMemory(updated, isLocal: isLocal, insertIfMissing: false)
            if hadLinkedSchedule {
                await refreshCodeStateQuietly()
            }
        } catch {
            completeThreadFieldOverlay(
                id: id,
                rev: overlayRev,
                isLocal: isLocal,
                succeeded: false
            )
            rollbackCodeThread(id: id, isLocal: isLocal) { current in
                var copy = current
                copy.snoozedUntil = previous.snoozedUntil
                copy.snoozedScheduleId = previous.snoozedScheduleId
                if until != nil {
                    copy.reviewRequestedAt = previous.reviewRequestedAt
                    copy.reviewReason = previous.reviewReason
                    copy.reviewScheduleId = previous.reviewScheduleId
                    copy.reviewRunId = previous.reviewRunId
                }
                return copy
            }
            rebuildCodeCaches()
            showError(L("Couldn't update thread snooze. %@", error.localizedDescription))
            return
        }
        guard let until else {
            showInfo(L("Unsnoozed thread."))
            return
        }
        let wasSelected = selectedCodeThreadId == id
        if wasSelected {
            await selectNextActiveAfterHiding(hiddenId: id)
        }
        let text: String
        if CodeSnooze.isIndefinite(iso: until) {
            text = L("Snoozed indefinitely.")
        } else if let wake = CodeSnooze.wakeDescription(until: MorphPalette.parseDate(until)) {
            text = L("Snoozed until %@.", wake)
        } else {
            text = L("Snoozed thread.")
        }
        offerSnoozeUndo(previous: previous, wasSelected: wasSelected, text: text)
    }

    /// Snoozes a thread with a row of the snooze menu. A duration counts from now, not from when the menu opened,
    /// and a clock time that has passed since is refused.
    public func snoozeCodeThread(id: String, preset: CodeSnoozePreset) async {
        var picked = preset
        if !preset.isIndefinite {
            let now = Date()
            if preset.id.hasPrefix("after:"), let fresh = CodeSnooze.presets(now: now).first(where: { $0.id == preset.id }) {
                picked = fresh
            } else if preset.until <= now {
                showError(L("That snooze time has passed. Choose another time."))
                return
            }
        }
        await snoozeCodeThread(id: id, until: picked.untilISO)
    }

    /// Brings a snoozed thread back to the list now.
    public func wakeCodeThread(id: String) async {
        await snoozeCodeThread(id: id, until: nil)
    }

    /// Snoozes a thread until an existing bound schedule's next run, so it automatically returns to Review when the schedule fires.
    public func snoozeCodeThreadUntilSchedule(id: String, schedule: CodeSchedule) async {
        guard var thread = codeThread(id: id) else { return }
        let isLocal = isLocalCodeThread(id)
        let previous = thread
        let overlayRev = beginThreadFieldOverlay(id: id, isLocal: isLocal) { overlay, rev in
            overlay.snoozedScheduleId = .set(schedule.id, rev: rev)
            overlay.snoozedUntil = .set(schedule.nextRunAt, rev: rev)
            overlay.clearReviewRev = rev
        }
        thread.snoozedScheduleId = schedule.id
        thread.snoozedUntil = schedule.nextRunAt
        thread.reviewRequestedAt = nil
        thread.reviewReason = nil
        thread.reviewScheduleId = nil
        thread.reviewRunId = nil
        if stickyTriageThreadId == id {
            stickyTriageThreadId = nil
            stickyTriageStatus = nil
        }
        if inlineReviewScheduledThreadId == id {
            inlineReviewScheduledThreadId = nil
        }
        applyThreadUpdateInMemory(thread, isLocal: isLocal)
        do {
            let updated = try await codeTransport(local: isLocal).snoozeCodeThreadUntilSchedule(threadId: id, scheduleId: schedule.id)
            completeThreadFieldOverlay(
                id: id,
                rev: overlayRev,
                isLocal: isLocal,
                succeeded: true
            )
            guard !pendingDeletedCodeThreadIds.contains(id) else {
                return
            }
            applyThreadUpdateInMemory(updated, isLocal: isLocal, insertIfMissing: false)
        } catch {
            completeThreadFieldOverlay(
                id: id,
                rev: overlayRev,
                isLocal: isLocal,
                succeeded: false
            )
            rollbackCodeThread(id: id, isLocal: isLocal) { current in
                var copy = current
                copy.snoozedScheduleId = previous.snoozedScheduleId
                copy.snoozedUntil = previous.snoozedUntil
                copy.reviewRequestedAt = previous.reviewRequestedAt
                copy.reviewReason = previous.reviewReason
                copy.reviewScheduleId = previous.reviewScheduleId
                copy.reviewRunId = previous.reviewRunId
                return copy
            }
            rebuildCodeCaches()
            showError(L("Couldn't update thread snooze. %@", error.localizedDescription))
            return
        }
        let wasSelected = selectedCodeThreadId == id
        if wasSelected {
            await selectNextActiveAfterHiding(hiddenId: id)
        }
        let text: String
        if let next = MorphCodeScheduledView.runTime(schedule.nextRunAt) {
            text = L("Snoozed until next scheduled run (%@).", next)
        } else {
            text = L("Snoozed until next scheduled run.")
        }
        offerSnoozeUndo(previous: previous, wasSelected: wasSelected, text: text)
    }

    /// Atomically snoozes a thread by time, bound schedule, or a new one-shot scheduled wakeup prompt.
    public func smartSnoozeCodeThread(threadId: String, input: CodeThreadSnoozeInput) async -> Bool {
        guard let thread = codeThread(id: threadId) else { return false }
        let isLocal = isLocalCodeThread(thread.id)
        do {
            let res = try await codeTransport(local: isLocal).smartSnoozeCodeThread(threadId: threadId, input: input)
            applyThreadUpdateInMemory(res.thread, isLocal: isLocal)
            if res.schedule != nil {
                await refreshCodeStateQuietly()
            }
            let wasSelected = selectedCodeThreadId == threadId
            if wasSelected {
                await selectNextActiveAfterHiding(hiddenId: threadId)
            }
            let text: String
            if let schedule = res.schedule, let next = MorphCodeScheduledView.runTime(schedule.nextRunAt ?? schedule.runAt) {
                text = L("Scheduled wakeup and snoozed until %@.", next)
            } else if let wake = CodeSnooze.wakeDescription(until: res.thread.snoozedUntilDate) {
                text = L("Snoozed until %@.", wake)
            } else {
                text = L("Snoozed thread.")
            }
            // Undoing wakes the thread, and the server then removes the one-time wakeup task made for it.
            offerSnoozeUndo(previous: thread, wasSelected: wasSelected, text: text)
            return true
        } catch {
            showError(L("Couldn't update thread snooze. %@", error.localizedDescription))
            return false
        }
    }

    // MARK: - Snooze and archive undo

    /// Shows the snooze's notice with Undo. A snooze made while the last one's notice still shows joins it, so one
    /// Undo takes back all of them.
    private func offerSnoozeUndo(previous: CodeThread, wasSelected: Bool, text: String) {
        var batch = UndoBatch<CodeThread>()
        if case .codeSnooze(let live)? = liveUndoAction {
            batch = live
        }
        // A thread snoozed twice in a row goes back to how it was before the first.
        batch.add(previous, movedOn: wasSelected, selectionAfter: selectedCodeThreadId)
        offerUndo(batch.count > 1 ? L("Snoozed %@ threads.", batch.count) : text, action: .codeSnooze(batch))
    }

    /// Takes back a snooze: each thread returns to how it was, whether in the list, in Review or in an earlier snooze.
    func undoCodeThreadSnooze(_ batch: UndoBatch<CodeThread>) async {
        let now = Date()
        let activeSchedules = activeCodeScheduleIds
        var failure: Error?
        for previous in batch.entries.reversed() {
            guard var current = codeThread(id: previous.id) else { continue }
            let isLocal = isLocalCodeThread(previous.id)
            // Only the snooze and Review fields go back; the rest of the thread may have changed meanwhile.
            current.snoozedUntil = previous.snoozedUntil
            current.snoozedScheduleId = previous.snoozedScheduleId
            current.reviewRequestedAt = previous.reviewRequestedAt
            current.reviewReason = previous.reviewReason
            current.reviewScheduleId = previous.reviewScheduleId
            current.reviewRunId = previous.reviewRunId
            applyThreadUpdateInMemory(current, isLocal: isLocal)
            do {
                let transport = try await codeTransport(local: isLocal)
                var updated: CodeThread
                if let scheduleId = previous.snoozedScheduleId, previous.isScheduleSnoozed, activeSchedules.contains(scheduleId) {
                    updated = try await transport.snoozeCodeThreadUntilSchedule(threadId: previous.id, scheduleId: scheduleId)
                } else if previous.isPureTimeSnoozed(now: now), let until = previous.snoozedUntil {
                    updated = try await transport.snoozeCodeThread(threadId: previous.id, until: until)
                } else {
                    updated = try await transport.snoozeCodeThread(threadId: previous.id, until: nil)
                    if previous.isNeedsReview {
                        updated = try await transport.requestCodeThreadReview(threadId: previous.id, reason: previous.reviewReason)
                    }
                }
                applyThreadUpdateInMemory(updated, isLocal: isLocal)
            } catch {
                failure = error
            }
        }
        // A wakeup task made by the snooze is gone now, and a failed step leaves the server's word as the truth.
        await refreshCodeStateQuietly()
        if let failure {
            showError(L("Couldn't update thread snooze. %@", failure.localizedDescription))
            return
        }
        if let reselectId = batch.reselection(currentSelection: selectedCodeThreadId),
           let thread = codeThread(id: reselectId) {
            await selectCodeThread(thread)
        }
        showInfo(batch.count > 1 ? L("Undid snooze of %@ threads.", batch.count) : L("Undid snooze."))
    }

    /// Reserve one step before the network round trip so a second ⌘Z can take the previous step immediately.
    func undoCodeThreadArchive(_ history: CodeArchiveUndo, archived: Bool) async {
        var remaining = history
        while let step = remaining.popLast() {
            guard let current = codeThread(id: step.id),
                  current.isEffectivelyArchived == archived else { continue }
            if !remaining.isEmpty { offerArchiveUndo(remaining, archived: archived) }
            guard await setCodeThreadArchived(id: step.id, archived: !archived) else { return }
            if step.reopen, selectedCodeThreadId == nil,
               let restored = codeThread(id: step.id), !restored.isEffectivelyArchived {
                await selectCodeThread(restored)
            }
            if remaining.isEmpty, notice == nil {
                showInfo(UndoNoticeText.codeArchiveUndone(count: 1, archived: archived))
            }
            return
        }
    }

    /// Dismisses the top arrival state when an already-open thread is actively viewed in the foreground.
    func dismissCodeThreadReviewIfViewing(_ threadId: String, allowBoundWindow: Bool = false) {
        let visible = CodeThreadSelectionPolicy.isActivelyViewingThread(
            threadId: threadId,
            selectedThreadId: selectedCodeThread?.id,
            isThreadOnScreen: isCodeThreadOnScreen,
            isAppActive: isAppActive,
            didUserSelectThread: didUserSelectCodeThread,
            allowBoundWindow: allowBoundWindow
        )
        guard visible,
              let thread = codeThread(id: threadId),
              thread.isNeedsReview else { return }
        if isCodeScheduleRun(thread) {
            assignIfChanged(\.inlineReviewScheduledThreadId, thread.id)
        }
        _ = startDismissCodeThreadReview(id: threadId)
    }

    @discardableResult
    func startDismissCodeThreadReview(id: String) -> Task<Void, Never>? {
        guard (pendingReviewDismissThreadCounts[id] ?? 0) == 0,
              var thread = codeThread(id: id),
              thread.isNeedsReview,
              !isCodeThreadSnoozed(thread) else { return nil }
        let isLocal = isLocalCodeThread(id)
        let previous = thread
        let epoch = beginPendingReviewDismiss(id: id)
        thread.reviewRequestedAt = nil
        thread.reviewReason = nil
        thread.reviewScheduleId = nil
        thread.reviewRunId = nil
        applyThreadUpdateInMemory(thread, isLocal: isLocal)
        return Task { [weak self] in
            guard let self else { return }
            do {
                let updated = try await self.codeTransport(local: isLocal).dismissCodeThreadReview(threadId: id)
                self.endPendingReviewDismiss(
                    id: id,
                    epoch: epoch,
                    succeeded: true,
                    isLocal: isLocal
                )
                guard !self.pendingDeletedCodeThreadIds.contains(id) else {
                    return
                }
                self.applyThreadUpdateInMemory(updated, isLocal: isLocal, insertIfMissing: false)
            } catch {
                self.endPendingReviewDismiss(
                    id: id,
                    epoch: epoch,
                    succeeded: false,
                    isLocal: isLocal
                )
                self.rollbackCodeThread(id: id, isLocal: isLocal) { current in
                    var copy = current
                    copy.reviewRequestedAt = previous.reviewRequestedAt
                    copy.reviewReason = previous.reviewReason
                    copy.reviewScheduleId = previous.reviewScheduleId
                    copy.reviewRunId = previous.reviewRunId
                    return copy
                }
                self.rebuildCodeCaches()
                self.showError(L("Couldn't dismiss review. %@", error.localizedDescription))
            }
        }
    }

    /// Dismisses a thread from the top arrival section without archiving or deleting it.
    public func dismissCodeThreadReview(id: String) async {
        await startDismissCodeThreadReview(id: id)?.value
    }

    /// Dismisses every thread currently in the top arrival section.
    public func dismissAllCodeThreadReviews() async {
        let targets = reviewCodeThreads
        guard !targets.isEmpty else { return }
        for thread in targets {
            await dismissCodeThreadReview(id: thread.id)
        }
    }

    private func nextFallbackActiveCodeThread(excluding hiddenId: String? = nil) -> CodeThread? {
        let activeSchedules = activeCodeScheduleIds
        let candidates = listedCodeThreads.filter {
            $0.id != hiddenId
                && !isCodeScheduleRun($0)
                && $0.isActiveForTriage(activeScheduleIds: activeSchedules)
        }
        return candidates.first(where: { !$0.isNeedsReview }) ?? candidates.first
    }

    private func selectNextActiveAfterHiding(hiddenId: String) async {
        if inlineReviewScheduledThreadId == hiddenId {
            inlineReviewScheduledThreadId = nil
        }
        if let next = nextFallbackActiveCodeThread(excluding: hiddenId) {
            await selectCodeThread(next)
        } else {
            selectedCodeThreadId = nil
        }
    }

    /// Asks the server to regenerate a concise title for the thread using the member's current title style.
    public func regenerateCodeThreadTitle(id: String) async {
        let isLocal = isLocalCodeThread(id)
        do {
            let updated = try await codeTransport(local: isLocal).regenerateCodeThreadTitle(
                threadId: id,
                titleStyle: codeTitleStyle,
                titleFormat: codeTitleFormat
            )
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

    /// Selects the next active thread needing attention or Review in triage priority order.
    public func selectNextAttentionCodeThread() async {
        let now = Date()
        let activeSchedules = activeCodeScheduleIds
        let attentionThreads = listedCodeThreads
            .filter { thread in
                thread.isActiveForTriage(now: now, activeScheduleIds: activeSchedules)
                    && (thread.isNeedsReview || (!isCodeScheduleRun(thread) && codeVisualStatus(of: thread).needsAttention))
            }
            .sorted { a, b in
                if a.isNeedsReview != b.isNeedsReview { return a.isNeedsReview }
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

    /// Selects the previous (`delta < 0`) or next (`delta > 0`) active Morph Code thread in `codeCatalogIndex`
    /// canonical navigation order (`Working` -> `Thread Groups` -> `Pinned` -> `Projects`).
    public func selectAdjacentCodeThread(delta: Int) async {
        guard let targetId = codeCatalogIndex.adjacentThreadId(from: selectedCodeThreadId, delta: delta),
              let target = codeCatalogIndex.thread(id: targetId) else {
            return
        }
        codeDestination = .threads
        prepareSelectCodeThread(target)
        await selectCodeThread(target, alreadyPrepared: true)
    }

    /// Toggles a terminal tab in the right panel (`⌃\``): hides the panel while a terminal shows; otherwise switches to
    /// Code mode and shows the terminal shown last, or a new one.
    public func toggleCodeTerminalShortcut() {
        toggleCodeInspectorTab(.terminal)
    }

    /// Copies the deep link for a Morph Code thread (`morph://code/thread/<id>`) to the clipboard.
    public func copyCodeThreadDeepLink(id: String) {
        let url = "morph://code/thread/\(id)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
        showInfo(L("Copied thread link."))
    }

    /// Clears any sticky triage slot (for example when leaving the thread workspace back to the iPhone list).
    public func clearStickyTriageSelection() {
        assignIfChanged(\.stickyTriageThreadId, nil)
        assignIfChanged(\.stickyTriageStatus, nil)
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
        clearPendingRead(id: threadId)
        if let overlay = pendingThreadFieldOverlays[threadId], overlay.inFlightCount == 0 {
            pendingThreadFieldOverlays.removeValue(forKey: threadId)
        }
        guard var thread = codeThread(id: threadId) else { return }
        if thread.unreadCount > 0 || thread.archivedAt != nil || thread.settledAt != nil || thread.snoozedUntil != nil || thread.snoozedScheduleId != nil || thread.reviewRequestedAt != nil {
            thread.unreadCount = 0
            thread.archivedAt = nil
            thread.settledAt = nil
            thread.snoozedUntil = nil
            thread.snoozedScheduleId = nil
            thread.reviewRequestedAt = nil
            thread.reviewReason = nil
            thread.reviewScheduleId = nil
            thread.reviewRunId = nil
            applyThreadUpdateInMemory(thread, isLocal: isLocalCodeThread(threadId))
        }
    }

    /// Marks a thread's finished turn as seen, or as not seen yet the way Mail marks a message unread. The open
    /// thread marked unread stays unread until the member opens another thread.
    public func setCodeThreadUnread(id: String, unread: Bool) async {
        guard var thread = codeThread(id: id) else { return }
        let isLocal = isLocalCodeThread(id)
        let previousUnreadCount = thread.unreadCount
        let previousKeptUnread = keptUnreadThreadId
        thread.unreadCount = unread ? max(thread.unreadCount, 1) : 0
        if stickyTriageThreadId == id {
            stickyTriageThreadId = nil
            stickyTriageStatus = nil
        }
        var readEpoch: UInt64?
        var unreadOverlayRev: UInt64?
        if unread {
            clearPendingRead(id: id)
            unreadOverlayRev = beginThreadFieldOverlay(id: id, isLocal: isLocal) { overlay, rev in
                overlay.unread = .set(true, rev: rev)
            }
        } else {
            readEpoch = beginPendingRead(id: id)
        }
        keptUnreadThreadId = unread ? id : nil
        applyThreadUpdateInMemory(thread, isLocal: isLocal)
        do {
            let transport = try await codeTransport(local: isLocal)
            if unread {
                let updated = try await transport.markCodeThreadUnread(threadId: id)
                if let unreadOverlayRev {
                    completeThreadFieldOverlay(
                        id: id,
                        rev: unreadOverlayRev,
                        isLocal: isLocal,
                        succeeded: true
                    )
                }
                guard !pendingDeletedCodeThreadIds.contains(id) else {
                    return
                }
                applyThreadUpdateInMemory(updated, isLocal: isLocal, insertIfMissing: false)
            } else {
                try await transport.markCodeThreadRead(threadId: id)
                if let readEpoch {
                    endPendingRead(
                        id: id,
                        epoch: readEpoch,
                        succeeded: true,
                        isLocal: isLocal
                    )
                }
            }
        } catch {
            if let unreadOverlayRev {
                completeThreadFieldOverlay(
                    id: id,
                    rev: unreadOverlayRev,
                    isLocal: isLocal,
                    succeeded: false
                )
            }
            if let readEpoch {
                endPendingRead(
                    id: id,
                    epoch: readEpoch,
                    succeeded: false,
                    isLocal: isLocal
                )
            }
            keptUnreadThreadId = previousKeptUnread
            rollbackCodeThread(id: id, isLocal: isLocal) { current in
                var copy = current
                copy.unreadCount = previousUnreadCount
                return copy
            }
            rebuildCodeCaches()
            showError(L("Couldn't update read status. %@", error.localizedDescription))
        }
    }

    /// Adds images to the composer once each is read and made into a PNG, JPEG, GIF or WebP every engine takes
    /// (`CodeImageNormalizer`). They are read off the main thread, in the order given, with a placeholder tile each
    /// meanwhile. One that cannot be read is named in an error and the rest still attach.
}

struct CodeThreadPendingOverlay: Sendable {
    enum FieldUpdate<Value: Sendable>: Sendable {
        case unchanged
        case set(Value, rev: UInt64)
    }

    var inFlightCount: Int = 0
    var isLocal: Bool = false
    var minSnapshotSeq: UInt64 = 0
    var completedAt: Date?
    var archivedAt: FieldUpdate<String?> = .unchanged
    var settledAt: FieldUpdate<String?> = .unchanged
    var pinned: FieldUpdate<Bool?> = .unchanged
    var title: FieldUpdate<String> = .unchanged
    var snoozedUntil: FieldUpdate<String?> = .unchanged
    var snoozedScheduleId: FieldUpdate<String?> = .unchanged
    var clearReviewRev: UInt64?
    var unread: FieldUpdate<Bool> = .unchanged

    var hasAnyField: Bool {
        if case .set = archivedAt { return true }
        if case .set = settledAt { return true }
        if case .set = pinned { return true }
        if case .set = title { return true }
        if case .set = snoozedUntil { return true }
        if case .set = snoozedScheduleId { return true }
        if clearReviewRev != nil { return true }
        if case .set = unread { return true }
        return false
    }

    mutating func clearFields(matching rev: UInt64) {
        if case .set(_, let r) = archivedAt, r == rev { archivedAt = .unchanged }
        if case .set(_, let r) = settledAt, r == rev { settledAt = .unchanged }
        if case .set(_, let r) = pinned, r == rev { pinned = .unchanged }
        if case .set(_, let r) = title, r == rev { title = .unchanged }
        if case .set(_, let r) = snoozedUntil, r == rev { snoozedUntil = .unchanged }
        if case .set(_, let r) = snoozedScheduleId, r == rev { snoozedScheduleId = .unchanged }
        if clearReviewRev == rev { clearReviewRev = nil }
        if case .set(_, let r) = unread, r == rev { unread = .unchanged }
    }

    func matchesSnapshot(_ thread: CodeThread) -> Bool {
        if case .set(let expected, _) = archivedAt, (thread.archivedAt != nil) != (expected != nil) { return false }
        if case .set(let expected, _) = settledAt, (thread.settledAt != nil) != (expected != nil) { return false }
        if case .set(let expected, _) = pinned, thread.pinned != expected { return false }
        if case .set(let expected, _) = title, thread.title != expected { return false }
        if case .set(let expected, _) = snoozedUntil, thread.snoozedUntil != expected { return false }
        if case .set(let expected, _) = snoozedScheduleId, thread.snoozedScheduleId != expected { return false }
        if clearReviewRev != nil, thread.isNeedsReview { return false }
        if case .set(let expectedUnread, _) = unread, (thread.unreadCount > 0) != expectedUnread { return false }
        return true
    }

    func apply(to thread: inout CodeThread) {
        if case .set(let value, _) = archivedAt { thread.archivedAt = value }
        if case .set(let value, _) = settledAt { thread.settledAt = value }
        if case .set(let value, _) = pinned { thread.pinned = value }
        if case .set(let value, _) = title { thread = thread.withOptimistic(title: value) }
        if case .set(let value, _) = snoozedUntil { thread.snoozedUntil = value }
        if case .set(let value, _) = snoozedScheduleId { thread.snoozedScheduleId = value }
        if clearReviewRev != nil {
            thread.reviewRequestedAt = nil
            thread.reviewReason = nil
            thread.reviewScheduleId = nil
            thread.reviewRunId = nil
        }
        if case .set(let isUnread, _) = unread {
            thread.unreadCount = isUnread ? max(thread.unreadCount, 1) : 0
        }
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
            directAccess: directAccess,
            schedules: schedules,
            capabilities: capabilities,
            titleAutoRefresh: titleAutoRefresh
        )
    }

    /// Returns a copy with `approval` restored into the current snapshot if not already present (for targeted rollback).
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
            directAccess: directAccess,
            schedules: schedules,
            capabilities: capabilities,
            titleAutoRefresh: titleAutoRefresh
        )
    }

    /// Returns a copy with an answered question removed (for optimistic question responses).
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
            directAccess: directAccess,
            schedules: schedules,
            capabilities: capabilities,
            titleAutoRefresh: titleAutoRefresh
        )
    }
}
