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
            ["approval", "failed", "done-new", "sticky-read", "done-old", "running", "idle-new", "idle-old"]
        )
        // Only the first calm row ("idle-new") carries the divider marker.
        XCTAssertEqual(
            entries.filter(\.startsCalmGroup).map(\.thread.id),
            ["idle-new"]
        )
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
                .quickArchive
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
            .quickArchive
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
}
