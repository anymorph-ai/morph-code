import XCTest
@testable import MorphCore

final class CodeMessagePaginationTests: XCTestCase {
    private func makeMessage(_ id: String, content: String? = nil) -> CodeMessage {
        CodeMessage(
            id: id,
            threadId: "t1",
            role: "assistant",
            content: content ?? "body-\(id)",
            createdAt: "2026-12-04T00:00:00Z"
        )
    }

    func testInitialLoadReturnsLatestPageAndMetadata() {
        let latest = [makeMessage("m1"), makeMessage("m2")]
        let merged = CodeMessagePagination.mergeLatestPage(
            existing: [],
            existingHasMore: nil,
            latest: latest,
            latestHasMore: false,
            latestTotalCount: 2
        )
        XCTAssertEqual(merged.messages.map(\.id), ["m1", "m2"])
        XCTAssertFalse(merged.hasMore)
        XCTAssertEqual(merged.totalCount, 2)
    }

    func testChangedMessageRevisionDoesNotKeepUnvalidatedOlderMessages() {
        let merged = CodeMessagePagination.mergeLatestPage(
            existing: [makeMessage("older"), makeMessage("first"), makeMessage("last")],
            existingHasMore: false,
            latest: [makeMessage("first", content: "updated"), makeMessage("last")],
            latestHasMore: true,
            latestTotalCount: 3,
            messageRevisionChanged: true
        )
        XCTAssertEqual(merged.messages.map(\.id), ["first", "last"])
        XCTAssertEqual(merged.messages.first?.content, "updated")
        XCTAssertTrue(merged.hasMore)
        XCTAssertEqual(merged.totalCount, 3)
    }
    func testRefreshPreservesLoadedOlderPrefixWhenPagesOverlap() {
        let existing = (1...10).map { makeMessage("m\($0)") }
        let latest = (6...12).map { makeMessage("m\($0)") }
        let merged = CodeMessagePagination.mergeLatestPage(
            existing: existing,
            existingHasMore: false,
            latest: latest,
            latestHasMore: true,
            latestTotalCount: 12
        )
        XCTAssertEqual(merged.messages.map(\.id), (1...12).map { "m\($0)" })
        XCTAssertFalse(merged.hasMore)
        XCTAssertEqual(merged.totalCount, 12)
    }

    func testRefreshKeepsHasMoreTrueWhenOlderMessagesStillRemainOnServer() {
        let existing = (5...10).map { makeMessage("m\($0)") }
        let latest = (7...12).map { makeMessage("m\($0)") }
        let merged = CodeMessagePagination.mergeLatestPage(
            existing: existing,
            existingHasMore: true,
            latest: latest,
            latestHasMore: true,
            latestTotalCount: 14
        )
        XCTAssertEqual(merged.messages.map(\.id), (5...12).map { "m\($0)" })
        XCTAssertTrue(merged.hasMore)
        XCTAssertEqual(merged.totalCount, 14)
    }

    func testRefreshReplacesExistingWhenServerReturnsCompleteHistory() {
        let existing = (1...6).map { makeMessage("m\($0)") }
        let latest = [makeMessage("m1"), makeMessage("m2"), makeMessage("m3-edited")]
        let merged = CodeMessagePagination.mergeLatestPage(
            existing: existing,
            existingHasMore: false,
            latest: latest,
            latestHasMore: false,
            latestTotalCount: 3
        )
        XCTAssertEqual(merged.messages.map(\.id), ["m1", "m2", "m3-edited"])
        XCTAssertFalse(merged.hasMore)
        XCTAssertEqual(merged.totalCount, 3)
    }

    func testRefreshDoesNotStitchAcrossGapWhenPagesAreDisjoint() {
        let existing = (1...4).map { makeMessage("m\($0)") }
        let latest = (10...14).map { makeMessage("m\($0)") }
        let merged = CodeMessagePagination.mergeLatestPage(
            existing: existing,
            existingHasMore: false,
            latest: latest,
            latestHasMore: true,
            latestTotalCount: 14
        )
        XCTAssertEqual(merged.messages.map(\.id), (10...14).map { "m\($0)" })
        XCTAssertTrue(merged.hasMore)
        XCTAssertEqual(merged.totalCount, 14)
    }

    func testRefreshReplacesOverlappingMessagesWithLatestServerCopy() {
        let existing = [
            makeMessage("m1", content: "old-1"),
            makeMessage("m2", content: "old-2"),
            makeMessage("m3", content: "old-3"),
        ]
        let latest = [
            makeMessage("m2", content: "new-2"),
            makeMessage("m3", content: "new-3"),
            makeMessage("m4", content: "new-4"),
        ]
        let merged = CodeMessagePagination.mergeLatestPage(
            existing: existing,
            existingHasMore: false,
            latest: latest,
            latestHasMore: true,
            latestTotalCount: 4
        )
        XCTAssertEqual(merged.messages.map(\.id), ["m1", "m2", "m3", "m4"])
        XCTAssertEqual(merged.messages.map(\.content), ["old-1", "new-2", "new-3", "new-4"])
        XCTAssertFalse(merged.hasMore)
        XCTAssertEqual(merged.totalCount, 4)
    }

    func testRefreshHandlesEmptyLatestPage() {
        let existing = [makeMessage("m1"), makeMessage("m2")]
        let merged = CodeMessagePagination.mergeLatestPage(
            existing: existing,
            existingHasMore: false,
            latest: [],
            latestHasMore: false,
            latestTotalCount: 0
        )
        XCTAssertTrue(merged.messages.isEmpty)
        XCTAssertFalse(merged.hasMore)
        XCTAssertEqual(merged.totalCount, 0)
    }

    func testRefreshFallsBackToExistingHasMoreWhenTotalCountIsAbsent() {
        let existing = (5...10).map { makeMessage("m\($0)") }
        let latest = (7...12).map { makeMessage("m\($0)") }

        let stillMore = CodeMessagePagination.mergeLatestPage(
            existing: existing,
            existingHasMore: true,
            latest: latest,
            latestHasMore: true,
            latestTotalCount: nil
        )
        XCTAssertEqual(stillMore.messages.map(\.id), (5...12).map { "m\($0)" })
        XCTAssertTrue(stillMore.hasMore)
        XCTAssertEqual(stillMore.totalCount, 8)

        let exhausted = CodeMessagePagination.mergeLatestPage(
            existing: existing,
            existingHasMore: false,
            latest: latest,
            latestHasMore: true,
            latestTotalCount: nil
        )
        XCTAssertEqual(exhausted.messages.map(\.id), (5...12).map { "m\($0)" })
        XCTAssertFalse(exhausted.hasMore)
        XCTAssertEqual(exhausted.totalCount, 8)
    }

    func testDeltaFetchRequiresKnownBaselineAndDetectsMissingMessagesByTotalCount() {
        XCTAssertFalse(
            CodeMessagePagination.shouldAllowDeltaFetch(
                force: false,
                existingCount: 3,
                knownOmittedOlderCount: nil,
                threadMessageRevision: 0,
                syncedMessageRevision: nil
            )
        )

        XCTAssertTrue(
            CodeMessagePagination.shouldAllowDeltaFetch(
                force: false,
                existingCount: 80,
                knownOmittedOlderCount: 20,
                threadMessageRevision: 2,
                syncedMessageRevision: 2
            )
        )

        XCTAssertFalse(
            CodeMessagePagination.shouldAllowDeltaFetch(
                force: false,
                existingCount: 80,
                knownOmittedOlderCount: 20,
                threadMessageRevision: 3,
                syncedMessageRevision: 2
            )
        )

        XCTAssertTrue(
            CodeMessagePagination.isDeltaResultConsistent(
                mergedCount: 82,
                omittedOlderCount: 20,
                serverTotalCount: 102
            )
        )

        XCTAssertFalse(
            CodeMessagePagination.isDeltaResultConsistent(
                mergedCount: 81,
                omittedOlderCount: 20,
                serverTotalCount: 102
            )
        )
        XCTAssertFalse(
            CodeMessagePagination.isDeltaResultConsistent(
                mergedCount: 3,
                omittedOlderCount: 0,
                serverTotalCount: 4
            )
        )
    }
}
