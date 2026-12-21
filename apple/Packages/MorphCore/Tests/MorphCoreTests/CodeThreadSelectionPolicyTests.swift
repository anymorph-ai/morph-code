import XCTest
@testable import MorphCore

final class CodeThreadSelectionPolicyTests: XCTestCase {
    private func thread(
        _ id: String,
        projectId: String = "p1",
        archivedAt: String? = nil,
        settledAt: String? = nil,
        snoozedUntil: String? = nil,
        pinned: Bool? = nil,
        unreadCount: Int = 0
    ) -> CodeThread {
        CodeThread(
            id: id,
            projectId: projectId,
            memberId: "seongyun",
            title: id,
            model: "auto",
            provider: "auto",
            executionTarget: .cloud,
            status: "idle",
            pinned: pinned,
            unreadCount: unreadCount,
            archivedAt: archivedAt,
            createdAt: "2026-12-13T00:00:00Z",
            updatedAt: "2026-12-13T00:00:00Z",
            settledAt: settledAt,
            snoozedUntil: snoozedUntil
        )
    }

    func testResolveSelectedThreadReturnsNilWhenSelectedIdIsNilEvenWhenOtherActiveThreadsExist() {
        let activeA = thread("a")
        let activeB = thread("b")

        XCTAssertNil(
            CodeThreadSelectionPolicy.resolveSelectedThread(selectedThreadId: nil, in: [activeA, activeB])
        )
    }

    func testResolveSelectedThreadReturnsExactMatchingThreadIncludingArchivedThread() {
        let archived = thread("archived", archivedAt: "2026-12-13T01:00:00Z")
        let active = thread("active")

        XCTAssertEqual(
            CodeThreadSelectionPolicy.resolveSelectedThread(selectedThreadId: "archived", in: [archived, active])?.id,
            "archived"
        )
        XCTAssertNil(
            CodeThreadSelectionPolicy.resolveSelectedThread(selectedThreadId: "missing", in: [archived, active])
        )
    }

    func testHydratedSelectionLeavesColdLaunchEmptyEvenWhenPinnedOrUnreadThreadsExist() {
        let pinnedUnread = thread("pinned-unread", pinned: true, unreadCount: 2)
        let activeUnread = thread("active-unread", unreadCount: 1)

        XCTAssertNil(
            CodeThreadSelectionPolicy.resolveHydratedSelectionId(
                currentSelectedId: nil,
                threads: [pinnedUnread, activeUnread]
            )
        )
    }

    func testHydratedSelectionPreservesExistingSelectionIncludingArchivedOrSnoozedThreads() {
        let active = thread("active")
        let snoozed = thread("snoozed", snoozedUntil: "2099-01-01T00:00:00Z")
        let archived = thread("archived", archivedAt: "2026-12-13T01:00:00Z")

        XCTAssertEqual(
            CodeThreadSelectionPolicy.resolveHydratedSelectionId(
                currentSelectedId: "active",
                threads: [active, snoozed, archived]
            ),
            "active"
        )
        XCTAssertEqual(
            CodeThreadSelectionPolicy.resolveHydratedSelectionId(
                currentSelectedId: "snoozed",
                threads: [active, snoozed, archived]
            ),
            "snoozed"
        )
        XCTAssertEqual(
            CodeThreadSelectionPolicy.resolveHydratedSelectionId(
                currentSelectedId: "archived",
                threads: [active, snoozed, archived]
            ),
            "archived"
        )
    }

    func testHydratedSelectionClearsDeletedThreadInsteadOfJumpingToAnotherThread() {
        let unreadOther = thread("other", unreadCount: 1)

        XCTAssertNil(
            CodeThreadSelectionPolicy.resolveHydratedSelectionId(
                currentSelectedId: "deleted",
                threads: [unreadOther]
            )
        )
    }

    func testActivelyViewingThreadRequiresExplicitUserSelectionUnlessBoundWindow() {
        XCTAssertFalse(
            CodeThreadSelectionPolicy.isActivelyViewingThread(
                threadId: "t1",
                selectedThreadId: "t1",
                isThreadOnScreen: true,
                isAppActive: true,
                didUserSelectThread: false
            )
        )
        XCTAssertTrue(
            CodeThreadSelectionPolicy.isActivelyViewingThread(
                threadId: "t1",
                selectedThreadId: "t1",
                isThreadOnScreen: true,
                isAppActive: true,
                didUserSelectThread: true
            )
        )
        XCTAssertFalse(
            CodeThreadSelectionPolicy.isActivelyViewingThread(
                threadId: "t1",
                selectedThreadId: "t1",
                isThreadOnScreen: false,
                isAppActive: true,
                didUserSelectThread: true
            )
        )
        XCTAssertFalse(
            CodeThreadSelectionPolicy.isActivelyViewingThread(
                threadId: "t1",
                selectedThreadId: "t2",
                isThreadOnScreen: true,
                isAppActive: true,
                didUserSelectThread: true
            )
        )
        XCTAssertFalse(
            CodeThreadSelectionPolicy.isActivelyViewingThread(
                threadId: "t1",
                selectedThreadId: "t1",
                isThreadOnScreen: true,
                isAppActive: false,
                didUserSelectThread: true,
                allowBoundWindow: true
            )
        )
        XCTAssertTrue(
            CodeThreadSelectionPolicy.isActivelyViewingThread(
                threadId: "t1",
                selectedThreadId: nil,
                isThreadOnScreen: false,
                isAppActive: true,
                didUserSelectThread: false,
                allowBoundWindow: true
            )
        )
    }
}
