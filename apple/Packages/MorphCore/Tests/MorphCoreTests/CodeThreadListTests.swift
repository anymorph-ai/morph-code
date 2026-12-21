import XCTest
@testable import MorphCore

final class CodeThreadListTests: XCTestCase {
    private func thread(
        _ id: String,
        projectId: String = "p1",
        parent: String? = nil,
        pinned: Bool = false,
        status: String = "idle",
        unreadCount: Int = 0,
        updatedAt: String = "2026-12-01T00:00:00Z",
        archivedAt: String? = nil,
        settledAt: String? = nil,
        snoozedUntil: String? = nil
    ) -> CodeThread {
        CodeThread(
            id: id,
            projectId: projectId,
            memberId: "aaron",
            title: id,
            model: "auto",
            provider: "auto",
            executionTarget: .cloud,
            status: status,
            pinned: pinned,
            unreadCount: unreadCount,
            archivedAt: archivedAt,
            createdAt: "2026-12-01T00:00:00Z",
            updatedAt: updatedAt,
            settledAt: settledAt,
            snoozedUntil: snoozedUntil,
            parentThreadId: parent
        )
    }

    private func project(_ id: String, name: String, createdAt: String) -> CodeProject {
        CodeProject(
            id: id,
            memberId: "aaron",
            name: name,
            workspacePath: "/tmp/\(name)",
            createdAt: createdAt,
            updatedAt: createdAt
        )
    }

    /// Each entry as its id behind one ">" per level of nesting.
    private func outline(_ threads: [CodeThread]) -> [String] {
        CodeThread.nestedByParent(threads).map { String(repeating: ">", count: $0.depth) + $0.thread.id }
    }

    func testDelegatedThreadsFollowTheThreadTheyWereDelegatedFrom() {
        // Newest first, as the sidebar lists them: the delegated threads are newer than their parent.
        let threads = [
            thread("child-b", parent: "parent"),
            thread("other"),
            thread("child-a", parent: "parent"),
            thread("grandchild", parent: "child-a"),
            thread("parent"),
        ]
        // The parent's threads take the place of the newest of them, so recent work stays at the top.
        XCTAssertEqual(outline(threads), ["parent", ">child-b", ">child-a", ">>grandchild", "other"])
    }

    func testDelegatedThreadWithoutItsParentInTheListStaysATopLevelRow() {
        let threads = [thread("orphan", parent: "archived-parent"), thread("other")]
        XCTAssertEqual(outline(threads), ["orphan", "other"])
    }

    func testParentCycleListsEachThreadOnce() {
        let threads = [thread("a", parent: "b"), thread("b", parent: "a"), thread("self", parent: "self")]
        let ids = CodeThread.nestedByParent(threads).map(\.thread.id)
        XCTAssertEqual(ids.sorted(), ["a", "b", "self"])
    }

    func testPinnedSectionHoldsPinnedThreadsAndEveryThreadDelegatedFromThem() {
        let threads = [
            thread("pinned", pinned: true),
            thread("child", parent: "pinned"),
            thread("grandchild", parent: "child"),
            thread("other"),
            thread("other-child", parent: "other"),
            thread("loop-a", parent: "loop-b"),
            thread("loop-b", parent: "loop-a"),
        ]
        XCTAssertEqual(CodeThread.pinnedSectionIds(in: threads), ["pinned", "child", "grandchild"])
    }

    func testVisualStatusPrecedenceCoversAllAttentionAndRunningStates() {
        let runningWithApproval = thread("a", status: "running", unreadCount: 1)
        XCTAssertEqual(
            runningWithApproval.visualStatus(signals: CodeThreadSignals(isRunning: true, hasPendingApproval: true)),
            .awaitingAction
        )
        let runningWithQuestion = thread("q", status: "running")
        XCTAssertEqual(
            runningWithQuestion.visualStatus(signals: CodeThreadSignals(isRunning: true, hasPendingQuestion: true)),
            .awaitingAction
        )
        let browserHandoff = thread("b", status: "idle")
        XCTAssertEqual(
            browserHandoff.visualStatus(signals: CodeThreadSignals(hasBrowserHandoff: true)),
            .awaitingAction
        )

        let unreadFailed = thread("f1", status: "error", unreadCount: 1)
        XCTAssertEqual(unreadFailed.visualStatus(), .failed)
        XCTAssertTrue(unreadFailed.visualStatus().needsAttention)

        // Reading a failed thread clears its attention dot so it stops nagging permanently.
        let readFailed = thread("f2", status: "error", unreadCount: 0)
        XCTAssertEqual(readFailed.visualStatus(), .idle)
        XCTAssertFalse(readFailed.visualStatus().needsAttention)

        let runningStaleUnread = thread("r", status: "running", unreadCount: 1)
        XCTAssertEqual(runningStaleUnread.visualStatus(signals: CodeThreadSignals(isRunning: true)), .running)
        XCTAssertFalse(runningStaleUnread.visualStatus(signals: CodeThreadSignals(isRunning: true)).needsAttention)

        let completed = thread("c", status: "idle", unreadCount: 1)
        XCTAssertEqual(completed.visualStatus(), .completedUnread)
        XCTAssertTrue(completed.visualStatus().needsAttention)

        let idle = thread("i", status: "idle", unreadCount: 0)
        XCTAssertEqual(idle.visualStatus(), .idle)
        XCTAssertFalse(idle.visualStatus().needsAttention)
    }

    func testEffectivelyArchivedUnifiesSettledAndSnoozeUsesReferenceDate() {
        let archived = thread("a", archivedAt: "2026-12-01T10:00:00Z")
        let settled = thread("s", settledAt: "2026-12-01T11:00:00Z")
        let active = thread("x")
        XCTAssertTrue(archived.isEffectivelyArchived)
        XCTAssertTrue(settled.isEffectivelyArchived)
        XCTAssertFalse(active.isEffectivelyArchived)
        XCTAssertEqual(settled.archiveTimestamp, "2026-12-01T11:00:00Z")

        let snoozed = thread("sn", snoozedUntil: "2026-12-02T12:00:00Z")
        let before = ISO8601DateFormatter().date(from: "2026-12-02T11:00:00Z")!
        let after = ISO8601DateFormatter().date(from: "2026-12-02T13:00:00Z")!
        XCTAssertTrue(snoozed.isSnoozed(now: before))
        XCTAssertFalse(snoozed.isSnoozed(now: after))
        XCTAssertNotNil(snoozed.snoozedUntilDate)
    }

    func testNestedByTriageSortsByStatusMarksCalmDividerAndPreservesStickySelection() {
        let idleNew = thread("idle-new", updatedAt: "2026-12-02T10:00:00Z")
        let idleOld = thread("idle-old", updatedAt: "2026-12-02T01:00:00Z")
        let running = thread("running", status: "running", updatedAt: "2026-12-02T09:00:00Z")
        let doneOld = thread("done-old", unreadCount: 1, updatedAt: "2026-12-02T02:00:00Z")
        let doneNew = thread("done-new", unreadCount: 1, updatedAt: "2026-12-02T08:00:00Z")
        let failed = thread("failed", status: "error", unreadCount: 1, updatedAt: "2026-12-02T03:00:00Z")
        let approval = thread("approval", status: "awaiting_approval", updatedAt: "2026-12-02T01:30:00Z")
        // Just clicked: unreadCount is already 0, but stickyTop holds it in the completed tier until focus leaves.
        let stickyJustRead = thread("sticky-read", unreadCount: 0, updatedAt: "2026-12-02T05:00:00Z")

        let entries = CodeThread.nestedByTriage(
            [idleOld, idleNew, running, doneOld, doneNew, failed, approval, stickyJustRead],
            signals: { CodeThreadSignals(isRunning: $0.status == "running") },
            stickyThreadId: stickyJustRead.id,
            stickyStatus: .completedUnread
        )

        XCTAssertEqual(
            entries.map(\.thread.id),
            ["approval", "failed", "running", "done-new", "sticky-read", "done-old", "idle-new", "idle-old"]
        )
        // Only the first calm row ("idle-new") carries the divider marker.
        XCTAssertEqual(
            entries.filter(\.startsCalmGroup).map(\.thread.id),
            ["idle-new"]
        )
    }

    func testVisualStatusOrderingPlacesRunningAboveCompletedUnread() {
        XCTAssertLessThan(CodeThreadVisualStatus.awaitingAction, .failed)
        XCTAssertLessThan(CodeThreadVisualStatus.failed, .running)
        XCTAssertLessThan(CodeThreadVisualStatus.running, .completedUnread)
        XCTAssertLessThan(CodeThreadVisualStatus.completedUnread, .idle)

        let stillRunning = thread("running", status: "running", updatedAt: "2026-12-02T08:00:00Z")
        let justCompleted = thread("completed", status: "idle", unreadCount: 1, updatedAt: "2026-12-02T10:00:00Z")
        let calm = thread("idle", status: "idle", unreadCount: 0, updatedAt: "2026-12-02T09:00:00Z")

        let entries = CodeThread.nestedByTriage(
            [justCompleted, calm, stillRunning],
            signals: { CodeThreadSignals(isRunning: $0.status == "running") }
        )

        XCTAssertEqual(entries.map(\.thread.id), ["running", "completed", "idle"])
        XCTAssertEqual(entries.filter(\.startsCalmGroup).map(\.thread.id), ["idle"])
    }

    func testNestedByTriageLiftsParentWhenDelegatedChildCompletes() {
        let idleParent = thread("parent", updatedAt: "2026-12-02T01:00:00Z")
        let doneChild = thread("child", parent: "parent", unreadCount: 1, updatedAt: "2026-12-02T02:00:00Z")
        let otherIdle = thread("other", updatedAt: "2026-12-02T09:00:00Z")

        let entries = CodeThread.nestedByTriage(
            [otherIdle, idleParent, doneChild],
            signals: { _ in CodeThreadSignals() }
        )

        XCTAssertEqual(entries.map(\.thread.id), ["parent", "child", "other"])
        XCTAssertEqual(entries.map(\.depth), [0, 1, 0])
        XCTAssertEqual(entries.filter(\.startsCalmGroup).map(\.thread.id), ["other"])
    }

    func testProjectFolderSummaryRespectsExpandedVsCollapsedVisibility() {
        let running = thread("r", status: "running")
        let done = thread("d", unreadCount: 1)
        let failed = thread("f", status: "error", unreadCount: 1)
        let approval = thread("a", status: "awaiting_approval")
        let idle = thread("i")

        let runningOnly = CodeProjectFolderSummary.summarize([running]) { CodeThreadSignals(isRunning: $0.status == "running") }
        XCTAssertNil(runningOnly.headerStatus(isExpanded: true))
        XCTAssertEqual(runningOnly.headerCount(isExpanded: true), 0)
        XCTAssertEqual(runningOnly.headerStatus(isExpanded: false), .running)
        XCTAssertEqual(runningOnly.headerCount(isExpanded: false), 1)

        let completedOnly = CodeProjectFolderSummary.summarize([done, idle]) { _ in CodeThreadSignals() }
        XCTAssertNil(completedOnly.headerStatus(isExpanded: true))
        XCTAssertEqual(completedOnly.headerCount(isExpanded: true), 0)
        XCTAssertEqual(completedOnly.headerStatus(isExpanded: false), .completedUnread)
        XCTAssertEqual(completedOnly.headerCount(isExpanded: false), 1)

        let failedOnly = CodeProjectFolderSummary.summarize([failed]) { _ in CodeThreadSignals() }
        XCTAssertNil(failedOnly.headerStatus(isExpanded: true))
        XCTAssertEqual(failedOnly.headerCount(isExpanded: true), 0)
        XCTAssertEqual(failedOnly.headerStatus(isExpanded: false), .failed)
        XCTAssertEqual(failedOnly.headerCount(isExpanded: false), 1)

        let mixed = CodeProjectFolderSummary.summarize([running, done, approval]) { CodeThreadSignals(isRunning: $0.status == "running") }
        XCTAssertNil(mixed.headerStatus(isExpanded: true))
        XCTAssertEqual(mixed.headerCount(isExpanded: true), 0)
        XCTAssertEqual(mixed.headerStatus(isExpanded: false), .awaitingAction)
        XCTAssertEqual(mixed.headerCount(isExpanded: false), 2)
    }

    func testProjectOrderingPreservesSavedOrderAndReordersDragDrop() {
        let p1 = project("p1", name: "morph", createdAt: "2026-12-01T01:00:00Z")
        let p2 = project("p2", name: "web", createdAt: "2026-12-01T02:00:00Z")
        let p3 = project("p3", name: "ops", createdAt: "2026-12-01T03:00:00Z")

        // Saved order respected, stale id ignored, new project appended stably.
        let ordered = CodeProject.ordered([p3, p1, p2], savedIds: ["stale", "p2", "p1"])
        XCTAssertEqual(ordered.map(\.id), ["p2", "p1", "p3"])

        // Without saved order, projects sort stably by createdAt ascending (never jumping when updatedAt ticks).
        let initial = CodeProject.ordered([p3, p1, p2], savedIds: [])
        XCTAssertEqual(initial.map(\.id), ["p1", "p2", "p3"])

        // Dragging p3 to p1's slot moves it to index 0; dragging p1 to p3's slot moves it to index 2.
        XCTAssertEqual(CodeProject.reorderedIds(current: ["p1", "p2", "p3"], moving: "p3", to: "p1"), ["p3", "p1", "p2"])
        XCTAssertEqual(CodeProject.reorderedIds(current: ["p1", "p2", "p3"], moving: "p1", to: "p3"), ["p2", "p3", "p1"])
    }

    func testTrailingAccessorySwapsStatusDotForQuickArchiveOnHoverWithoutStacking() {
        for status: CodeThreadVisualStatus in [.awaitingAction, .failed, .completedUnread] {
            XCTAssertEqual(
                CodeThreadTrailingAccessory.resolve(
                    visualStatus: status,
                    isRunning: false,
                    isHovered: false,
                    allowsQuickArchive: true
                ),
                .statusDot(status)
            )
            XCTAssertEqual(
                CodeThreadTrailingAccessory.resolve(
                    visualStatus: status,
                    isRunning: false,
                    isHovered: true,
                    allowsQuickArchive: true
                ),
                .quickActions(snooze: false, archive: true)
            )
            XCTAssertEqual(
                CodeThreadTrailingAccessory.resolve(
                    visualStatus: status,
                    isRunning: false,
                    isHovered: true,
                    allowsQuickArchive: false
                ),
                .statusDot(status)
            )
        }

        XCTAssertEqual(
            CodeThreadTrailingAccessory.resolve(visualStatus: .idle, isRunning: false, isHovered: false, allowsQuickArchive: true),
            .none
        )
        XCTAssertEqual(
            CodeThreadTrailingAccessory.resolve(visualStatus: .idle, isRunning: false, isHovered: true, allowsQuickArchive: true),
            .quickActions(snooze: false, archive: true)
        )

        XCTAssertEqual(
            CodeThreadTrailingAccessory.resolve(visualStatus: .running, isRunning: true, isHovered: true, allowsQuickArchive: true),
            .spinner
        )
        XCTAssertEqual(
            CodeThreadTrailingAccessory.resolve(visualStatus: .running, isRunning: false, isHovered: true, allowsQuickArchive: true),
            .spinner
        )
        XCTAssertEqual(
            CodeThreadTrailingAccessory.resolve(visualStatus: .awaitingAction, isRunning: true, isHovered: true, allowsQuickArchive: true),
            .statusDot(.awaitingAction)
        )
    }

    func testTrailingAccessoryShowsConnectingAndSyncingForRemoteMacThreads() {
        // Running thread on a reconnecting/offline remote Mac shows `.connecting` (T3-style) instead of fake spinner.
        XCTAssertEqual(
            CodeThreadTrailingAccessory.resolve(
                visualStatus: .running,
                isRunning: true,
                isHovered: false,
                allowsQuickArchive: true,
                remoteRowSyncState: .connecting
            ),
            .connecting
        )

        // Running thread whose remote Mac is online but stream is still attaching/syncing shows `.syncing`.
        XCTAssertEqual(
            CodeThreadTrailingAccessory.resolve(
                visualStatus: .running,
                isRunning: true,
                isHovered: false,
                allowsQuickArchive: true,
                remoteRowSyncState: .syncing
            ),
            .syncing
        )

        // Idle uncached thread actively loading messages shows `.syncing` until hydrated (unless hovered for quick archive).
        XCTAssertEqual(
            CodeThreadTrailingAccessory.resolve(
                visualStatus: .idle,
                isRunning: false,
                isHovered: false,
                allowsQuickArchive: true,
                remoteRowSyncState: .syncing
            ),
            .syncing
        )
        XCTAssertEqual(
            CodeThreadTrailingAccessory.resolve(
                visualStatus: .idle,
                isRunning: false,
                isHovered: true,
                allowsQuickArchive: true,
                remoteRowSyncState: .syncing
            ),
            .quickActions(snooze: false, archive: true)
        )

        // Attention dots still take precedence over background syncing.
        XCTAssertEqual(
            CodeThreadTrailingAccessory.resolve(
                visualStatus: .awaitingAction,
                isRunning: false,
                isHovered: false,
                allowsQuickArchive: false,
                remoteRowSyncState: .connecting
            ),
            .statusDot(.awaitingAction)
        )
    }

    func testRemoteMacConnectionStateResolution() {
        XCTAssertEqual(
            RemoteMacConnectionState.resolve(
                deviceName: "Mac Studio",
                hasReceivedStatus: false,
                isEventsSocketConnected: false,
                isReconnecting: false,
                isOnline: false,
                isSyncingWorkspace: false
            ),
            .connecting(deviceName: "Mac Studio")
        )
        XCTAssertEqual(
            RemoteMacConnectionState.resolve(
                deviceName: "Mac Studio",
                hasReceivedStatus: true,
                isEventsSocketConnected: false,
                isReconnecting: true,
                isOnline: false,
                isSyncingWorkspace: false
            ),
            .reconnecting(deviceName: "Mac Studio")
        )
        XCTAssertEqual(
            RemoteMacConnectionState.resolve(
                deviceName: "Mac Studio",
                hasReceivedStatus: true,
                isEventsSocketConnected: true,
                isReconnecting: false,
                isOnline: true,
                isSyncingWorkspace: true
            ),
            .syncing(deviceName: "Mac Studio")
        )
        XCTAssertEqual(
            RemoteMacConnectionState.resolve(
                deviceName: "Mac Studio",
                hasReceivedStatus: true,
                isEventsSocketConnected: true,
                isReconnecting: false,
                isOnline: true,
                isSyncingWorkspace: false
            ),
            .connected(deviceName: "Mac Studio")
        )
        XCTAssertEqual(
            RemoteMacConnectionState.resolve(
                deviceName: "Mac Studio",
                hasReceivedStatus: true,
                isEventsSocketConnected: true,
                isReconnecting: false,
                isOnline: false,
                isSyncingWorkspace: false
            ),
            .offline(deviceName: "Mac Studio")
        )
    }

    func testSidebarNavigationOrderMatchesPinnedAndProjectSectionsAndWraps() {
        let p1 = project("p1", name: "alpha", createdAt: "2026-12-01T01:00:00Z")
        let p2 = project("p2", name: "beta", createdAt: "2026-12-01T02:00:00Z")

        let pinnedA = thread("pin-a", projectId: "p2", pinned: true, updatedAt: "2026-12-01T01:00:00Z")
        let p1Active = thread("p1-run", projectId: "p1", status: "running", updatedAt: "2026-12-01T02:00:00Z")
        let p1Idle = thread("p1-idle", projectId: "p1", updatedAt: "2026-12-01T03:00:00Z")
        let p1Archived = thread("p1-arch", projectId: "p1", updatedAt: "2026-12-01T04:00:00Z", archivedAt: "2026-12-01T04:01:00Z")
        let p2Idle = thread("p2-idle", projectId: "p2", updatedAt: "2026-12-01T05:00:00Z")
        let schedRun = thread("sched-1", projectId: "p1", updatedAt: "2026-12-01T06:00:00Z")

        let all = [p2Idle, p1Idle, p1Archived, pinnedA, p1Active, schedRun]
        let listedUnder = ["p1": "p1", "p2": "p2"]
        let ordered = CodeThread.sidebarNavigationOrder(
            threads: all,
            projects: [p1, p2],
            listedUnder: listedUnder,
            excludingThreadIds: ["sched-1"],
            signals: { CodeThreadSignals(isRunning: $0.status == "running") }
        )

        XCTAssertEqual(ordered.map(\.id), ["pin-a", "p1-run", "p1-idle", "p2-idle"])

        // Next & previous wrap cleanly across pinned and folder sections.
        XCTAssertEqual(CodeThread.adjacentThread(from: "pin-a", in: ordered, delta: 1)?.id, "p1-run")
        XCTAssertEqual(CodeThread.adjacentThread(from: "p2-idle", in: ordered, delta: 1)?.id, "pin-a")
        XCTAssertEqual(CodeThread.adjacentThread(from: "pin-a", in: ordered, delta: -1)?.id, "p2-idle")
        XCTAssertEqual(CodeThread.adjacentThread(from: "p1-idle", in: ordered, delta: -1)?.id, "p1-run")

        // Unselected picks first when moving forward, last when moving backward.
        XCTAssertEqual(CodeThread.adjacentThread(from: nil, in: ordered, delta: 1)?.id, "pin-a")
        XCTAssertEqual(CodeThread.adjacentThread(from: nil, in: ordered, delta: -1)?.id, "p2-idle")

        // Single already-selected thread does not redundantly re-select itself.
        XCTAssertNil(CodeThread.adjacentThread(from: "pin-a", in: [pinnedA], delta: 1))
        XCTAssertNil(CodeThread.adjacentThread(from: nil, in: [], delta: 1))
    }

    func testControlShortcutFallbackHandlesKoreanIMEWithoutDoubleFiringUSLayout() {
        // US English ASCII characters already match SwiftUI menu equivalents -> fallback returns nil to avoid double-firing.
        XCTAssertNil(
            MorphControlShortcutFallback.resolve(
                keyCode: MorphControlShortcutFallback.ansiGraveKeyCode,
                control: true, shift: false, option: false, command: false,
                charactersIgnoringModifiers: "`"
            )
        )
        XCTAssertNil(
            MorphControlShortcutFallback.resolve(
                keyCode: MorphControlShortcutFallback.ansiGKeyCode,
                control: true, shift: true, option: false, command: false,
                charactersIgnoringModifiers: "G"
            )
        )
        XCTAssertNil(
            MorphControlShortcutFallback.resolve(
                keyCode: MorphControlShortcutFallback.ansiMKeyCode,
                control: true, shift: true, option: false, command: false,
                charactersIgnoringModifiers: "m"
            )
        )

        // Korean 2-Set IME emits ₩ / ㅎ / ㅡ -> fallback resolves cleanly.
        XCTAssertEqual(
            MorphControlShortcutFallback.resolve(
                keyCode: MorphControlShortcutFallback.ansiGraveKeyCode,
                control: true, shift: false, option: false, command: false,
                charactersIgnoringModifiers: "₩"
            ),
            .toggleTerminal
        )
        XCTAssertEqual(
            MorphControlShortcutFallback.resolve(
                keyCode: MorphControlShortcutFallback.ansiGKeyCode,
                control: true, shift: true, option: false, command: false,
                charactersIgnoringModifiers: "ㅎ"
            ),
            .openChanges
        )
        XCTAssertEqual(
            MorphControlShortcutFallback.resolve(
                keyCode: MorphControlShortcutFallback.ansiMKeyCode,
                control: true, shift: true, option: false, command: false,
                charactersIgnoringModifiers: "ㅡ"
            ),
            .openModelPicker
        )

        // Unmodified or non-Control backtick / won presses must never toggle the terminal.
        XCTAssertNil(
            MorphControlShortcutFallback.resolve(
                keyCode: MorphControlShortcutFallback.ansiGraveKeyCode,
                control: false, shift: false, option: false, command: false,
                charactersIgnoringModifiers: "`"
            )
        )
        XCTAssertNil(
            MorphControlShortcutFallback.resolve(
                keyCode: MorphControlShortcutFallback.ansiGraveKeyCode,
                control: false, shift: false, option: false, command: false,
                charactersIgnoringModifiers: "₩"
            )
        )
        XCTAssertNil(
            MorphControlShortcutFallback.resolve(
                keyCode: MorphControlShortcutFallback.ansiGraveKeyCode,
                control: false, shift: true, option: false, command: false,
                charactersIgnoringModifiers: "~"
            )
        )
        XCTAssertNil(
            MorphControlShortcutFallback.resolve(
                keyCode: MorphControlShortcutFallback.ansiGraveKeyCode,
                control: false, shift: false, option: true, command: false,
                charactersIgnoringModifiers: "`"
            )
        )
        XCTAssertNil(
            MorphControlShortcutFallback.resolve(
                keyCode: MorphControlShortcutFallback.ansiGraveKeyCode,
                control: false, shift: false, option: false, command: true,
                charactersIgnoringModifiers: "`"
            )
        )

        // Wrong modifiers must never match.
        XCTAssertNil(
            MorphControlShortcutFallback.resolve(
                keyCode: MorphControlShortcutFallback.ansiGraveKeyCode,
                control: true, shift: true, option: false, command: false,
                charactersIgnoringModifiers: "`"
            )
        )
        XCTAssertNil(
            MorphControlShortcutFallback.resolve(
                keyCode: MorphControlShortcutFallback.ansiGraveKeyCode,
                control: true, shift: true, option: false, command: false,
                charactersIgnoringModifiers: "₩"
            )
        )
        XCTAssertNil(
            MorphControlShortcutFallback.resolve(
                keyCode: MorphControlShortcutFallback.ansiGraveKeyCode,
                control: true, shift: false, option: true, command: false,
                charactersIgnoringModifiers: "`"
            )
        )
        XCTAssertNil(
            MorphControlShortcutFallback.resolve(
                keyCode: MorphControlShortcutFallback.ansiGraveKeyCode,
                control: true, shift: false, option: false, command: true,
                charactersIgnoringModifiers: "`"
            )
        )
        XCTAssertNil(
            MorphControlShortcutFallback.resolve(
                keyCode: MorphControlShortcutFallback.ansiGKeyCode,
                control: true, shift: false, option: false, command: false,
                charactersIgnoringModifiers: "ㅎ"
            )
        )
        XCTAssertNil(
            MorphControlShortcutFallback.resolve(
                keyCode: MorphControlShortcutFallback.ansiMKeyCode,
                control: true, shift: true, option: false, command: true,
                charactersIgnoringModifiers: "ㅡ"
            )
        )
    }

    func testFolderIconStateDistinguishesCollapsedEmptyAndNonEmpty() {
        XCTAssertEqual(CodeProjectFolderIconState.resolve(isExpanded: true, hasThreads: false), .open)
        XCTAssertEqual(CodeProjectFolderIconState.resolve(isExpanded: true, hasThreads: true), .open)
        XCTAssertEqual(CodeProjectFolderIconState.resolve(isExpanded: false, hasThreads: true), .closedWithThreads)
        XCTAssertEqual(CodeProjectFolderIconState.resolve(isExpanded: false, hasThreads: false), .closedEmpty)
    }

    func testProjectHeaderChromeHidesHoverBackgroundAtRestOnTouchPlatforms() {
        // Touch platforms (iOS/iPadOS) keep the quick "new thread" button visible at rest without painting a
        // permanent hover fill across every project header row.
        let touchResting = CodeProjectHeaderChrome.resolve(
            isPointerHovered: false,
            isTouchPlatform: true,
            isDraggingAnyProject: false
        )
        XCTAssertTrue(touchResting.showsNewThreadButton)
        XCTAssertFalse(touchResting.showsHoverBackground)

        // An indirect pointer (e.g. iPad trackpad) hovering the row reveals the hover fill as well.
        let touchPointerHovered = CodeProjectHeaderChrome.resolve(
            isPointerHovered: true,
            isTouchPlatform: true,
            isDraggingAnyProject: false
        )
        XCTAssertTrue(touchPointerHovered.showsNewThreadButton)
        XCTAssertTrue(touchPointerHovered.showsHoverBackground)

        // macOS hides both button and hover fill at rest and shows both while pointer-hovered.
        let desktopResting = CodeProjectHeaderChrome.resolve(
            isPointerHovered: false,
            isTouchPlatform: false,
            isDraggingAnyProject: false
        )
        XCTAssertFalse(desktopResting.showsNewThreadButton)
        XCTAssertFalse(desktopResting.showsHoverBackground)

        let desktopHovered = CodeProjectHeaderChrome.resolve(
            isPointerHovered: true,
            isTouchPlatform: false,
            isDraggingAnyProject: false
        )
        XCTAssertTrue(desktopHovered.showsNewThreadButton)
        XCTAssertTrue(desktopHovered.showsHoverBackground)

        // Reordering suppresses both the quick action and hover background on every platform.
        for isTouch in [false, true] {
            for isHovered in [false, true] {
                let dragging = CodeProjectHeaderChrome.resolve(
                    isPointerHovered: isHovered,
                    isTouchPlatform: isTouch,
                    isDraggingAnyProject: true
                )
                XCTAssertFalse(dragging.showsNewThreadButton)
                XCTAssertFalse(dragging.showsHoverBackground)
            }
        }
    }

    func testProjectReorderByInsertionIndexCoversAllBoundariesAndNoOps() {
        let ids = ["a", "b", "c", "d"]

        // No-op boundaries immediately before or after the dragged item.
        XCTAssertFalse(CodeProject.canReorder(current: ids, moving: "a", toInsertionIndex: 0))
        XCTAssertFalse(CodeProject.canReorder(current: ids, moving: "a", toInsertionIndex: 1))
        XCTAssertEqual(CodeProject.reorderedIds(current: ids, moving: "a", toInsertionIndex: 0), ids)
        XCTAssertEqual(CodeProject.reorderedIds(current: ids, moving: "a", toInsertionIndex: 1), ids)

        // Move downward to middle and very end.
        XCTAssertTrue(CodeProject.canReorder(current: ids, moving: "a", toInsertionIndex: 2))
        XCTAssertEqual(CodeProject.reorderedIds(current: ids, moving: "a", toInsertionIndex: 2), ["b", "a", "c", "d"])
        XCTAssertTrue(CodeProject.canReorder(current: ids, moving: "a", toInsertionIndex: 4))
        XCTAssertEqual(CodeProject.reorderedIds(current: ids, moving: "a", toInsertionIndex: 4), ["b", "c", "d", "a"])

        // Move upward to top and middle.
        XCTAssertTrue(CodeProject.canReorder(current: ids, moving: "d", toInsertionIndex: 0))
        XCTAssertEqual(CodeProject.reorderedIds(current: ids, moving: "d", toInsertionIndex: 0), ["d", "a", "b", "c"])
        XCTAssertTrue(CodeProject.canReorder(current: ids, moving: "c", toInsertionIndex: 1))
        XCTAssertEqual(CodeProject.reorderedIds(current: ids, moving: "c", toInsertionIndex: 1), ["a", "c", "b", "d"])

        // Out-of-bounds clamping and unknown/single-item guards.
        XCTAssertEqual(CodeProject.reorderedIds(current: ids, moving: "c", toInsertionIndex: -5), ["c", "a", "b", "d"])
        XCTAssertEqual(CodeProject.reorderedIds(current: ids, moving: "b", toInsertionIndex: 99), ["a", "c", "d", "b"])
        XCTAssertFalse(CodeProject.canReorder(current: ids, moving: "missing", toInsertionIndex: 2))
        XCTAssertEqual(CodeProject.reorderedIds(current: ids, moving: "missing", toInsertionIndex: 2), ids)
        XCTAssertFalse(CodeProject.canReorder(current: ["only"], moving: "only", toInsertionIndex: 0))
        XCTAssertFalse(CodeProject.canReorder(current: ["only"], moving: "only", toInsertionIndex: 1))
    }
}
