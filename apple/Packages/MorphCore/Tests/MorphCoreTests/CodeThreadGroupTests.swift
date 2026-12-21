import XCTest
@testable import MorphCore

final class CodeThreadGroupTests: XCTestCase {
    // MARK: - Fixtures

    private func makeThread(
        id: String = "cth-1",
        status: String = "idle",
        archivedAt: String? = nil,
        settledAt: String? = nil,
        snoozedUntil: String? = nil,
        snoozedScheduleId: String? = nil,
        linkedPRs: [CodeLinkedPR]? = nil
    ) -> CodeThread {
        CodeThread(
            id: id,
            projectId: "proj-1",
            memberId: "aaron",
            title: "Thread \(id)",
            model: "agy/gemini-4-neon-medium",
            provider: "agy",
            executionTarget: .local,
            status: status,
            archivedAt: archivedAt,
            createdAt: "2026-12-10T10:00:00Z",
            updatedAt: "2026-12-10T10:05:00Z",
            settledAt: settledAt,
            snoozedUntil: snoozedUntil,
            snoozedScheduleId: snoozedScheduleId,
            linkedPRs: linkedPRs
        )
    }

    private func isWorking(
        _ thread: CodeThread,
        hasActiveRun: Bool = false,
        hasPendingApproval: Bool = false,
        hasPendingQuestion: Bool = false,
        hasError: Bool = false
    ) -> Bool {
        CodeSidebarWorkingClassifier.isWorking(
            thread: thread,
            hasActiveRun: hasActiveRun,
            hasPendingApproval: hasPendingApproval,
            hasPendingQuestion: hasPendingQuestion,
            hasError: hasError
        )
    }

    private func makeGroup(
        id: String,
        name: String? = nil,
        sortOrder: Int,
        createdAt: String,
        threadIds: [String] = []
    ) -> CodeThreadGroup {
        CodeThreadGroup(
            id: id,
            memberId: "aaron",
            name: name ?? "Group \(id)",
            sortOrder: sortOrder,
            collapsed: false,
            threadIds: threadIds,
            createdAt: createdAt,
            updatedAt: createdAt
        )
    }

    // MARK: - Working classifier

    func testRunningThreadIsWorking() {
        XCTAssertTrue(isWorking(makeThread(status: "running")))
        XCTAssertTrue(isWorking(makeThread(status: " Running ")))
        XCTAssertTrue(isWorking(makeThread(status: "idle"), hasActiveRun: true))
    }

    func testActivePRWatchIsWorking() {
        let watched = makeThread(
            status: "idle",
            linkedPRs: [CodeLinkedPR(number: 12, url: "https://github.com/o/r/pull/12", watched: true)]
        )
        XCTAssertTrue(isWorking(watched))
        XCTAssertTrue(CodeSidebarWorkingClassifier.hasActivePRWatch(watched))

        let unwatched = makeThread(
            status: "idle",
            linkedPRs: [CodeLinkedPR(number: 13, url: "https://github.com/o/r/pull/13", watched: false)]
        )
        XCTAssertFalse(isWorking(unwatched))
    }

    func testRunningWithPendingApprovalIsNotWorking() {
        XCTAssertFalse(isWorking(makeThread(status: "running"), hasActiveRun: true, hasPendingApproval: true))
    }

    func testRunningWithPendingQuestionIsNotWorking() {
        XCTAssertFalse(isWorking(makeThread(status: "running"), hasActiveRun: true, hasPendingQuestion: true))
    }

    func testErroredThreadIsNotWorking() {
        XCTAssertFalse(isWorking(makeThread(status: "running"), hasActiveRun: true, hasError: true))
        XCTAssertFalse(isWorking(makeThread(status: "error"), hasActiveRun: true))
        XCTAssertFalse(isWorking(makeThread(status: "failed"), hasActiveRun: true))
    }

    func testIdleOrCompletedThreadIsNotWorking() {
        XCTAssertFalse(isWorking(makeThread(status: "idle")))
        XCTAssertFalse(isWorking(makeThread(status: "completed")))
    }

    func testPutAwayRunningThreadIsNotWorking() {
        XCTAssertFalse(isWorking(makeThread(status: "running", archivedAt: "2026-12-10T11:00:00Z"), hasActiveRun: true))
        XCTAssertFalse(isWorking(makeThread(status: "running", settledAt: "2026-12-10T11:00:00Z"), hasActiveRun: true))
        XCTAssertFalse(isWorking(makeThread(status: "running", snoozedUntil: "2026-12-11T09:00:00Z"), hasActiveRun: true))
        XCTAssertFalse(isWorking(makeThread(status: "running", snoozedScheduleId: "sch-1"), hasActiveRun: true))
    }

    func testPartitionPreservesOrderInBothBuckets() {
        let threads = [
            makeThread(id: "a", status: "idle"),
            makeThread(id: "b", status: "running"),
            makeThread(id: "c", status: "completed"),
            makeThread(id: "d", status: "running"),
            makeThread(id: "e", status: "idle"),
        ]
        let result = CodeSidebarWorkingClassifier.partition(threads) { self.isWorking($0) }
        XCTAssertEqual(result.primary.map(\.id), ["a", "c", "e"])
        XCTAssertEqual(result.working.map(\.id), ["b", "d"])
    }

    func testWorkingEntryKeepsItsDestinationAcrossServerReordering() {
        let first = makeThread(id: "a", status: "running")
        let second = makeThread(id: "b", status: "running")
        let optimistic = makeThread(id: "c")
        let confirmed = makeThread(id: "c", status: "running")
        let entering = CodeSidebarWorkingClassifier.displayOrder([first, second, optimistic], previousIds: ["a", "b"])
        XCTAssertEqual(entering.map(\.id), ["c", "a", "b"])
        let refreshed = CodeSidebarWorkingClassifier.displayOrder([second, confirmed, first], previousIds: entering.map(\.id))
        XCTAssertEqual(refreshed, [confirmed, first, second])
    }

    func testWorkingReturnRemovesOnlyDeparturesAndKeepsNewBatchOrder() {
        let threads = ["b", "d", "a", "e"].map { makeThread(id: $0, status: "running") }
        let ordered = CodeSidebarWorkingClassifier.displayOrder(threads, previousIds: ["a", "c", "b"])
        XCTAssertEqual(ordered.map(\.id), ["d", "e", "a", "b"])
        XCTAssertEqual(CodeSidebarWorkingClassifier.displayOrder(threads, previousIds: []), threads)
        XCTAssertTrue(CodeSidebarWorkingClassifier.displayOrder([], previousIds: ["a"]).isEmpty)
    }

    // MARK: - Working row subtitle policy

    func testWorkingRowPolicyDefaultsToShowingProjectSubtitle() {
        XCTAssertTrue(CodeSidebarWorkingRowPolicy.defaultShowsProjectSubtitle)
        XCTAssertEqual(CodeSidebarWorkingRowPolicy.showsProjectSubtitleKey, "morph.code.workingShowsProjectSubtitle")
    }

    func testWorkingRowPolicyResolvesSubtitleAndTooltip() {
        XCTAssertEqual(
            CodeSidebarWorkingRowPolicy.displayedSubtitle(projectName: "sample-web", showsProjectSubtitle: true),
            "sample-web"
        )
        XCTAssertEqual(
            CodeSidebarWorkingRowPolicy.displayedSubtitle(projectName: "  morph  ", showsProjectSubtitle: true),
            "morph"
        )
        XCTAssertNil(
            CodeSidebarWorkingRowPolicy.displayedSubtitle(projectName: "   ", showsProjectSubtitle: true)
        )
        XCTAssertNil(
            CodeSidebarWorkingRowPolicy.displayedSubtitle(projectName: nil, showsProjectSubtitle: true)
        )
        XCTAssertNil(
            CodeSidebarWorkingRowPolicy.hoverTooltip(projectName: "sample-web", showsProjectSubtitle: true)
        )

        XCTAssertNil(
            CodeSidebarWorkingRowPolicy.displayedSubtitle(projectName: "sample-web", showsProjectSubtitle: false)
        )
        XCTAssertEqual(
            CodeSidebarWorkingRowPolicy.hoverTooltip(projectName: "sample-web", showsProjectSubtitle: false),
            "sample-web"
        )
        XCTAssertEqual(
            CodeSidebarWorkingRowPolicy.hoverTooltip(projectName: "  anymorph-monorepo  ", showsProjectSubtitle: false),
            "anymorph-monorepo"
        )
        XCTAssertNil(
            CodeSidebarWorkingRowPolicy.hoverTooltip(projectName: "  ", showsProjectSubtitle: false)
        )
        XCTAssertNil(
            CodeSidebarWorkingRowPolicy.hoverTooltip(projectName: nil, showsProjectSubtitle: false)
        )
    }

    func testWorkingRowPolicyProducesCompactRowPaddingWhenSubtitleHidden() {
        let shown = CodeSidebarWorkingRowPolicy.displayedSubtitle(projectName: "sample-web", showsProjectSubtitle: true)
        let hidden = CodeSidebarWorkingRowPolicy.displayedSubtitle(projectName: "sample-web", showsProjectSubtitle: false)

        XCTAssertEqual(
            CodeSidebarProjectSpacing.threadRowVerticalPadding(isTouchPlatform: false, hasSubtitle: shown != nil),
            CodeSidebarProjectSpacing.threadRowVerticalPadding
        )
        XCTAssertEqual(
            CodeSidebarProjectSpacing.threadRowVerticalPadding(isTouchPlatform: false, hasSubtitle: hidden != nil),
            CodeSidebarProjectSpacing.threadRowVerticalPadding
        )
        XCTAssertEqual(
            CodeSidebarProjectSpacing.threadRowVerticalPadding(isTouchPlatform: true, hasSubtitle: shown != nil),
            CodeSidebarProjectSpacing.touchTwoLineThreadRowVerticalPadding
        )
        XCTAssertEqual(
            CodeSidebarProjectSpacing.threadRowVerticalPadding(isTouchPlatform: true, hasSubtitle: hidden != nil),
            CodeSidebarProjectSpacing.touchSingleLineThreadRowVerticalPadding
        )
    }

    // MARK: - Coding

    func testGroupRoundTripsThroughJSON() throws {
        let group = CodeThreadGroup(
            id: "ctg-1",
            memberId: "aaron",
            name: "Launch",
            sortOrder: 3,
            collapsed: true,
            threadIds: ["cth-1", "cth-2"],
            createdAt: "2026-12-10T10:00:00Z",
            updatedAt: "2026-12-10T10:05:00Z"
        )
        let data = try JSONEncoder().encode(CodeThreadGroupResponse(group: group))
        let decoded = try JSONDecoder().decode(CodeThreadGroupResponse.self, from: data)
        XCTAssertEqual(decoded.group, group)

        let list = try JSONDecoder().decode(
            CodeThreadGroupListResponse.self,
            from: try JSONEncoder().encode(CodeThreadGroupListResponse(groups: [group]))
        )
        XCTAssertEqual(list.groups, [group])
    }

    func testGroupDecodesDefaultsWhenOptionalFieldsOmitted() throws {
        let json = #"{"groups":[{"id":"ctg-2","name":"Bare"}]}"#
        let decoded = try JSONDecoder().decode(CodeThreadGroupListResponse.self, from: Data(json.utf8))
        let group = try XCTUnwrap(decoded.groups.first)
        XCTAssertEqual(group.id, "ctg-2")
        XCTAssertEqual(group.name, "Bare")
        XCTAssertNil(group.memberId)
        XCTAssertEqual(group.sortOrder, 0)
        XCTAssertFalse(group.collapsed)
        XCTAssertEqual(group.threadIds, [])
        XCTAssertEqual(group.createdAt, "")
        XCTAssertEqual(group.updatedAt, "")
    }

    // MARK: - LocalStore cache

    func testLocalStoreLoadsGroupsInSortOrder() throws {
        let store = try LocalStore(path: ":memory:")
        try store.replaceCodeThreadGroups([
            makeGroup(id: "g-c", sortOrder: 1, createdAt: "2026-12-10T10:00:00Z"),
            makeGroup(id: "g-b", sortOrder: 0, createdAt: "2026-12-10T11:00:00Z"),
            makeGroup(id: "g-a", sortOrder: 0, createdAt: "2026-12-10T11:00:00Z"),
            makeGroup(id: "g-z", sortOrder: 0, createdAt: "2026-12-10T09:00:00Z"),
            makeGroup(id: "g-ten", sortOrder: 10, createdAt: "2026-12-10T08:00:00Z"),
            makeGroup(id: "g-two", sortOrder: 2, createdAt: "2026-12-10T08:00:00Z"),
        ])
        let loaded = try store.loadCodeThreadGroups()
        XCTAssertEqual(loaded.map(\.id), ["g-z", "g-a", "g-b", "g-c", "g-two", "g-ten"])
    }

    func testLocalStoreReplaceRemovesStaleRowsAndKeepsPayload() throws {
        let store = try LocalStore(path: ":memory:")
        try store.replaceCodeThreadGroups([
            makeGroup(id: "g-1", sortOrder: 0, createdAt: "2026-12-10T10:00:00Z"),
            makeGroup(id: "g-2", sortOrder: 1, createdAt: "2026-12-10T10:00:00Z"),
        ])
        let updated = makeGroup(
            id: "g-2",
            name: "Renamed",
            sortOrder: 0,
            createdAt: "2026-12-10T10:00:00Z",
            threadIds: ["cth-9"]
        )
        try store.replaceCodeThreadGroups([updated])
        let loaded = try store.loadCodeThreadGroups()
        XCTAssertEqual(loaded, [updated])

        try store.replaceCodeThreadGroups([])
        XCTAssertEqual(try store.loadCodeThreadGroups(), [])
    }

    func testClearAllAccountScopedCachesRemovesGroups() throws {
        let store = try LocalStore(path: ":memory:")
        try store.replaceCodeThreadGroups([
            makeGroup(id: "g-1", sortOrder: 0, createdAt: "2026-12-10T10:00:00Z"),
        ])
        XCTAssertEqual(try store.loadCodeThreadGroups().count, 1)
        try store.clearCodeCache()
        XCTAssertEqual(try store.loadCodeThreadGroups(), [])
    }
}
