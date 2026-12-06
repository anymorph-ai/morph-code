import XCTest
@testable import MorphCore

final class CodeThreadSyncStateTests: XCTestCase {
    func testSyncSourceResolvesRemoteAndLocalPerPlatform() {
        XCTAssertEqual(CodeThreadSyncSource.resolve(isLocalThread: false, isMacOS: true), .cloud)
        XCTAssertEqual(CodeThreadSyncSource.resolve(isLocalThread: false, isMacOS: false), .cloud)
        XCTAssertEqual(CodeThreadSyncSource.resolve(isLocalThread: true, isMacOS: true), .localBridge)
        XCTAssertEqual(CodeThreadSyncSource.resolve(isLocalThread: true, isMacOS: false), .macRelay)

        XCTAssertTrue(CodeThreadSyncSource.cloud.isRemote)
        XCTAssertTrue(CodeThreadSyncSource.macRelay.isRemote)
        XCTAssertFalse(CodeThreadSyncSource.localBridge.isRemote)
    }

    func testUncachedRemoteThreadShowsEmptySyncingOnFrameZeroBeforeFetchStarts() {
        let presentation = CodeThreadSyncPresentation.resolve(
            hasMessages: false,
            hasActiveRun: false,
            isLoading: false,
            hasSyncedOnce: false,
            loadError: nil,
            source: .cloud
        )
        XCTAssertEqual(presentation, .emptySyncing(.cloud))
    }

    func testUncachedMacRelayThreadShowsEmptySyncingWhileLoading() {
        let presentation = CodeThreadSyncPresentation.resolve(
            hasMessages: false,
            hasActiveRun: false,
            isLoading: true,
            hasSyncedOnce: false,
            loadError: nil,
            source: .macRelay
        )
        XCTAssertEqual(presentation, .emptySyncing(.macRelay))
    }

    func testGenuinelyEmptySyncedThreadClearsSyncIndicator() {
        let presentation = CodeThreadSyncPresentation.resolve(
            hasMessages: false,
            hasActiveRun: false,
            isLoading: false,
            hasSyncedOnce: true,
            loadError: nil,
            source: .cloud
        )
        XCTAssertEqual(presentation, .none)
    }

    func testEmptyThreadShowsErrorWhenLoadFailsAndClearsErrorWhileRetrying() {
        let failed = CodeThreadSyncPresentation.resolve(
            hasMessages: false,
            hasActiveRun: false,
            isLoading: false,
            hasSyncedOnce: false,
            loadError: "The request timed out.",
            source: .cloud
        )
        XCTAssertEqual(failed, .emptyError(source: .cloud, message: "The request timed out."))

        let retrying = CodeThreadSyncPresentation.resolve(
            hasMessages: false,
            hasActiveRun: false,
            isLoading: true,
            hasSyncedOnce: false,
            loadError: "The request timed out.",
            source: .cloud
        )
        XCTAssertEqual(retrying, .emptySyncing(.cloud))
    }

    func testCachedThreadSyncingInBackgroundShowsDelayedInlinePill() {
        let syncing = CodeThreadSyncPresentation.resolve(
            hasMessages: true,
            hasActiveRun: false,
            isLoading: true,
            hasSyncedOnce: true,
            loadError: nil,
            source: .cloud
        )
        XCTAssertEqual(syncing, .inlineSyncing(.cloud, immediate: false))

        let settled = CodeThreadSyncPresentation.resolve(
            hasMessages: true,
            hasActiveRun: false,
            isLoading: false,
            hasSyncedOnce: true,
            loadError: nil,
            source: .cloud
        )
        XCTAssertEqual(settled, .none)
    }

    func testRunningRemoteThreadWithoutHistoryShowsImmediateInlinePill() {
        let beforeFetch = CodeThreadSyncPresentation.resolve(
            hasMessages: false,
            hasActiveRun: true,
            isLoading: false,
            hasSyncedOnce: false,
            loadError: nil,
            source: .cloud
        )
        XCTAssertEqual(beforeFetch, .inlineSyncing(.cloud, immediate: true))

        let whileFetching = CodeThreadSyncPresentation.resolve(
            hasMessages: false,
            hasActiveRun: true,
            isLoading: true,
            hasSyncedOnce: false,
            loadError: nil,
            source: .macRelay
        )
        XCTAssertEqual(whileFetching, .inlineSyncing(.macRelay, immediate: true))
    }

    func testNewlyCreatedLocalThreadWithActiveRunShowsNoSyncIndicator() {
        let presentation = CodeThreadSyncPresentation.resolve(
            hasMessages: false,
            hasActiveRun: true,
            isLoading: false,
            hasSyncedOnce: true,
            loadError: nil,
            source: .cloud
        )
        XCTAssertEqual(presentation, .none)
    }

    func testSnapshotReloadSkipsAlreadySyncedEmptyThreadWithoutTimestampChange() {
        XCTAssertFalse(
            CodeThreadSyncPresentation.shouldReloadOnSnapshot(
                updatedAtChanged: false,
                hasMessages: false,
                hasSyncedOnce: true,
                hasLoadError: false,
                isLoading: false
            )
        )
        XCTAssertTrue(
            CodeThreadSyncPresentation.shouldReloadOnSnapshot(
                updatedAtChanged: false,
                hasMessages: false,
                hasSyncedOnce: false,
                hasLoadError: false,
                isLoading: false
            )
        )
        XCTAssertFalse(
            CodeThreadSyncPresentation.shouldReloadOnSnapshot(
                updatedAtChanged: true,
                hasMessages: false,
                hasSyncedOnce: false,
                hasLoadError: false,
                isLoading: true
            )
        )
        XCTAssertTrue(
            CodeThreadSyncPresentation.shouldReloadOnSnapshot(
                updatedAtChanged: true,
                hasMessages: false,
                hasSyncedOnce: true,
                hasLoadError: false,
                isLoading: false
            )
        )
        XCTAssertTrue(
            CodeThreadSyncPresentation.shouldReloadOnSnapshot(
                updatedAtChanged: false,
                hasMessages: false,
                hasSyncedOnce: false,
                hasLoadError: true,
                isLoading: false
            )
        )
    }

    func testShouldFetchOnOpenRetriesFailedOrUncachedThreadsWithoutDuplicateFetches() {
        XCTAssertTrue(
            CodeThreadSyncPresentation.shouldFetchOnOpen(
                hasMessages: false,
                hasSyncedOnce: false,
                hasLoadError: false,
                isLoading: false
            )
        )
        XCTAssertTrue(
            CodeThreadSyncPresentation.shouldFetchOnOpen(
                hasMessages: false,
                hasSyncedOnce: true,
                hasLoadError: true,
                isLoading: false
            )
        )
        XCTAssertFalse(
            CodeThreadSyncPresentation.shouldFetchOnOpen(
                hasMessages: true,
                hasSyncedOnce: true,
                hasLoadError: false,
                isLoading: false
            )
        )
        XCTAssertFalse(
            CodeThreadSyncPresentation.shouldFetchOnOpen(
                hasMessages: false,
                hasSyncedOnce: false,
                hasLoadError: true,
                isLoading: true
            )
        )
    }

    func testChatRoomEmptyPresentationDistinguishesLoadingErrorAndEmptyStates() {
        XCTAssertEqual(
            ChatRoomEmptyPresentation.resolve(hasDetail: false, isLoading: true, loadError: nil, hasSearchQuery: false),
            .loading
        )
        XCTAssertEqual(
            ChatRoomEmptyPresentation.resolve(hasDetail: false, isLoading: false, loadError: "네트워크 오류", hasSearchQuery: false),
            .error("네트워크 오류")
        )
        XCTAssertEqual(
            ChatRoomEmptyPresentation.resolve(hasDetail: false, isLoading: true, loadError: "네트워크 오류", hasSearchQuery: false),
            .loading
        )
        XCTAssertEqual(
            ChatRoomEmptyPresentation.resolve(hasDetail: true, isLoading: false, loadError: nil, hasSearchQuery: false),
            .emptyRoom
        )
        XCTAssertEqual(
            ChatRoomEmptyPresentation.resolve(hasDetail: true, isLoading: false, loadError: nil, hasSearchQuery: true),
            .emptySearch
        )
    }

    func testWorkspaceTreeNodeStateDistinguishesLoadingFailureAndLoaded() {
        XCTAssertEqual(
            CodeWorkspaceTreeNodeState.resolve(hasEntries: false, isLoading: true, loadError: nil),
            .loading
        )
        XCTAssertEqual(
            CodeWorkspaceTreeNodeState.resolve(hasEntries: false, isLoading: false, loadError: "권한 없음"),
            .failed("권한 없음")
        )
        XCTAssertEqual(
            CodeWorkspaceTreeNodeState.resolve(hasEntries: false, isLoading: false, loadError: nil),
            .failed(nil)
        )
        XCTAssertEqual(
            CodeWorkspaceTreeNodeState.resolve(hasEntries: true, isLoading: false, loadError: "권한 없음"),
            .loaded
        )
    }
}
