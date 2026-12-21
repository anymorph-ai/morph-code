import XCTest
@testable import MorphCore

final class MacWarmDeckLayoutPolicyTests: XCTestCase {
    func testSiblingDeckAppliesComposerSafeAreaMinusHostBottomSafeArea() {
        XCTAssertEqual(
            MacWarmDeckLayoutPolicy.additionalBottomInset(
                placement: .siblingOutsideSafeArea,
                composerSafeAreaBottom: 124,
                hostBottomSafeArea: 0
            ),
            124
        )
        XCTAssertEqual(
            MacWarmDeckLayoutPolicy.additionalBottomInset(
                placement: .siblingOutsideSafeArea,
                composerSafeAreaBottom: 124,
                hostBottomSafeArea: 20
            ),
            104
        )
        XCTAssertEqual(
            MacWarmDeckLayoutPolicy.additionalBottomInset(
                placement: .siblingOutsideSafeArea,
                composerSafeAreaBottom: 12,
                hostBottomSafeArea: 20
            ),
            0
        )
    }

    func testNestedDeckInsideSafeAreaNeverDoubleAppliesComposerInset() {
        XCTAssertEqual(
            MacWarmDeckLayoutPolicy.additionalBottomInset(
                placement: .nestedInsideSafeArea,
                composerSafeAreaBottom: 124,
                hostBottomSafeArea: 0
            ),
            0
        )
    }

    func testNonFiniteOrNegativeInsetsClampToZero() {
        XCTAssertEqual(
            MacWarmDeckLayoutPolicy.additionalBottomInset(
                placement: .siblingOutsideSafeArea,
                composerSafeAreaBottom: .nan,
                hostBottomSafeArea: 0
            ),
            0
        )
        XCTAssertEqual(
            MacWarmDeckLayoutPolicy.additionalBottomInset(
                placement: .siblingOutsideSafeArea,
                composerSafeAreaBottom: 120,
                hostBottomSafeArea: -.infinity
            ),
            120
        )
        XCTAssertEqual(
            MacWarmDeckLayoutPolicy.additionalBottomInset(
                placement: .siblingOutsideSafeArea,
                composerSafeAreaBottom: -10,
                hostBottomSafeArea: 0
            ),
            0
        )
    }

    func testResolvedSyncBottomInsetPrefersReportedAndHandlesReadOnlyAndShrink() {
        // Read-only workspaces (e.g. subagent inspector pane) have no composer dock.
        XCTAssertEqual(
            MacWarmDeckLayoutPolicy.resolvedSyncBottomInset(
                reportedInset: 124,
                latestObservedInset: 124,
                isReadOnly: true
            ),
            0
        )
        // Before first geometry measurement lands on a newly attached deck, fall back to latest observed inset.
        XCTAssertEqual(
            MacWarmDeckLayoutPolicy.resolvedSyncBottomInset(
                reportedInset: 0,
                latestObservedInset: 124,
                isReadOnly: false
            ),
            124
        )
        // When a multi-line composer shrinks back to single line, trust the newer smaller reported inset.
        XCTAssertEqual(
            MacWarmDeckLayoutPolicy.resolvedSyncBottomInset(
                reportedInset: 124,
                latestObservedInset: 210,
                isReadOnly: false
            ),
            124
        )
    }

    func testDeckVisibilityForMainAndBoundWorkspaces() {
        // Main workspace follows appMode/codeDestination and hides when empty.
        XCTAssertTrue(
            MacWarmDeckLayoutPolicy.isDeckVisible(
                isBoundWorkspace: false,
                isBoundActive: true,
                isMainCodeWorkspaceVisible: true,
                isConversationEmpty: false,
                hasActiveThread: true
            )
        )
        XCTAssertFalse(
            MacWarmDeckLayoutPolicy.isDeckVisible(
                isBoundWorkspace: false,
                isBoundActive: true,
                isMainCodeWorkspaceVisible: false,
                isConversationEmpty: false,
                hasActiveThread: true
            )
        )
        XCTAssertFalse(
            MacWarmDeckLayoutPolicy.isDeckVisible(
                isBoundWorkspace: false,
                isBoundActive: true,
                isMainCodeWorkspaceVisible: true,
                isConversationEmpty: true,
                hasActiveThread: true
            )
        )
        XCTAssertFalse(
            MacWarmDeckLayoutPolicy.isDeckVisible(
                isBoundWorkspace: false,
                isBoundActive: true,
                isMainCodeWorkspaceVisible: true,
                isConversationEmpty: false,
                hasActiveThread: false
            )
        )

        // Bound workspaces (Side Chat, Secondary Window, Subagent) follow `isBoundActive`,
        // staying visible in secondary windows even when the main window switches to Team/Staff.
        XCTAssertTrue(
            MacWarmDeckLayoutPolicy.isDeckVisible(
                isBoundWorkspace: true,
                isBoundActive: true,
                isMainCodeWorkspaceVisible: false,
                isConversationEmpty: false,
                hasActiveThread: true
            )
        )
        XCTAssertFalse(
            MacWarmDeckLayoutPolicy.isDeckVisible(
                isBoundWorkspace: true,
                isBoundActive: false,
                isMainCodeWorkspaceVisible: true,
                isConversationEmpty: false,
                hasActiveThread: true
            )
        )
        XCTAssertFalse(
            MacWarmDeckLayoutPolicy.isDeckVisible(
                isBoundWorkspace: true,
                isBoundActive: true,
                isMainCodeWorkspaceVisible: true,
                isConversationEmpty: true,
                hasActiveThread: true
            )
        )
    }
}
