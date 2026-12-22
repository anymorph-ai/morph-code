import XCTest
@testable import MorphCore

final class ColumnLayoutTests: XCTestCase {
    func testInspectorResizeKeepsInlineColumnsStable() {
        let wide = MorphColumnLayout(width: 1200, isSidebarPinned: true, isSidebarCalledUp: false, isPaneOpen: true)
        XCTAssertEqual(wide.resizedPaneWidth(900), 508)
        XCTAssertEqual(wide.resizedPaneWidth(120), 300)
        let narrow = MorphColumnLayout(width: 834, isSidebarPinned: true, isSidebarCalledUp: false, isPaneOpen: true)
        XCTAssertEqual(narrow.resizedPaneWidth(900), 414)
        XCTAssertEqual(narrow.resizedPaneWidth(narrow.resizedPaneWidth(900) - 30), 384)
        XCTAssertEqual(narrow.resizedPaneWidth(MorphColumnLayout.paneWidth), 340)
    }

    func testOverlayWidthReservesDismissTargetAndMatchesEdgePull() {
        for open in [false, true] {
            let layout = MorphColumnLayout(width: 669, isSidebarPinned: true, isSidebarCalledUp: false, isPaneOpen: open)
            XCTAssertEqual(layout.resizedPaneWidth(800), 625)
            XCTAssertEqual(layout.resizedPaneWidth(500), 500)
        }
    }

    func testWideWindowKeepsAllThreeColumnsSideBySide() {
        // iPad Pro 13" portrait: 272 + 420 + 340 fits exactly.
        let layout = MorphColumnLayout(width: 1032, isSidebarPinned: true, isSidebarCalledUp: false, isPaneOpen: true)
        XCTAssertEqual(layout.sidebar, .inline)
        XCTAssertEqual(layout.pane, .inline)
    }

    func testOpeningThePaneFoldsASidebarThatNoLongerFits() {
        // iPad Pro 11" portrait and an unfolded iPhone Duo held wide, 951 points less the status bar's 84-point strip:
        // the pane takes the sidebar's room.
        for width in [834.0, 867.0] {
            let closed = MorphColumnLayout(width: width, isSidebarPinned: true, isSidebarCalledUp: false, isPaneOpen: false)
            XCTAssertEqual(closed.sidebar, .inline, "width \(width)")
            XCTAssertEqual(closed.pane, .hidden, "width \(width)")

            let open = MorphColumnLayout(width: width, isSidebarPinned: true, isSidebarCalledUp: false, isPaneOpen: true)
            XCTAssertEqual(open.sidebar, .hidden, "width \(width)")
            XCTAssertEqual(open.pane, .inline, "width \(width)")
            XCTAssertFalse(open.sidebarFits, "width \(width)")
        }
    }

    func testCalledUpSidebarSlidesOverWhenItDoesNotFit() {
        let layout = MorphColumnLayout(width: 834, isSidebarPinned: true, isSidebarCalledUp: true, isPaneOpen: true)
        XCTAssertEqual(layout.sidebar, .overlay)
        XCTAssertEqual(layout.pane, .inline)
    }

    func testPaneSlidesOverAMainAreaTooNarrowToShareWithIt() {
        // iPad mini portrait: the sidebar fits beside the main area, the pane does not.
        let layout = MorphColumnLayout(width: 744, isSidebarPinned: true, isSidebarCalledUp: false, isPaneOpen: true)
        XCTAssertEqual(layout.sidebar, .inline)
        XCTAssertEqual(layout.pane, .overlay)
        XCTAssertFalse(layout.paneFits)
    }

    func testAClosedPaneKnowsWhetherItWouldFitBesideTheMainArea() {
        XCTAssertTrue(MorphColumnLayout(width: 867, isSidebarPinned: true, isSidebarCalledUp: false, isPaneOpen: false).paneFits)
        XCTAssertFalse(MorphColumnLayout(width: 669, isSidebarPinned: true, isSidebarCalledUp: false, isPaneOpen: false).paneFits)
    }

    func testNarrowRegularWindowShowsOnlyTheMainAreaUntilAColumnIsCalledUp() {
        // An unfolded iPhone Duo held tall is regular width but only 669 points wide.
        let resting = MorphColumnLayout(width: 669, isSidebarPinned: true, isSidebarCalledUp: false, isPaneOpen: false)
        XCTAssertEqual(resting.sidebar, .hidden)
        XCTAssertEqual(resting.pane, .hidden)
        XCTAssertFalse(resting.sidebarFits)

        let calledUp = MorphColumnLayout(width: 669, isSidebarPinned: true, isSidebarCalledUp: true, isPaneOpen: false)
        XCTAssertEqual(calledUp.sidebar, .overlay)

        let pane = MorphColumnLayout(width: 669, isSidebarPinned: true, isSidebarCalledUp: false, isPaneOpen: true)
        XCTAssertEqual(pane.pane, .overlay)
    }

    func testHiddenSidebarStaysHiddenWhereItWouldFit() {
        let layout = MorphColumnLayout(width: 1194, isSidebarPinned: false, isSidebarCalledUp: false, isPaneOpen: false)
        XCTAssertEqual(layout.sidebar, .hidden)
        XCTAssertTrue(layout.sidebarFits)
    }

    func testCalledUpSidebarJoinsTheColumnsOnceTheWindowWidens() {
        let layout = MorphColumnLayout(width: 1194, isSidebarPinned: false, isSidebarCalledUp: true, isPaneOpen: true)
        XCTAssertEqual(layout.sidebar, .inline)
        XCTAssertEqual(layout.pane, .inline)
    }

    // MARK: - Dragging a column

    func testAPullStartsOnlyInTheStripAlongTheEdge() {
        XCTAssertTrue(MorphColumnDrag.startsPull(edgeDistance: 0))
        XCTAssertTrue(MorphColumnDrag.startsPull(edgeDistance: 24))
        XCTAssertFalse(MorphColumnDrag.startsPull(edgeDistance: 40))
        // Beyond the layout's edge, in iPhone Duo's column of bar buttons.
        XCTAssertFalse(MorphColumnDrag.startsPull(edgeDistance: -8))
    }

    func testAPullMovesSidewaysTowardTheMainArea() {
        XCTAssertTrue(MorphColumnDrag.pullsColumnIn(toward: 12, across: 3))
        // A scroll that happens to start at the edge.
        XCTAssertFalse(MorphColumnDrag.pullsColumnIn(toward: 4, across: -12))
        // Moving back toward the edge.
        XCTAssertFalse(MorphColumnDrag.pullsColumnIn(toward: -12, across: 0))
    }

    func testAColumnFollowsTheFingerBetweenHiddenAndFullyShown() {
        let width = MorphColumnLayout.sidebarWidth
        XCTAssertEqual(MorphColumnDrag.reveal(startsOpen: false, travel: 0, columnWidth: width), 0)
        XCTAssertEqual(MorphColumnDrag.reveal(startsOpen: false, travel: 136, columnWidth: width), 0.5)
        XCTAssertEqual(MorphColumnDrag.reveal(startsOpen: false, travel: 400, columnWidth: width), 1)
        XCTAssertEqual(MorphColumnDrag.reveal(startsOpen: false, travel: -30, columnWidth: width), 0)
        // An open column pushed back toward its edge.
        XCTAssertEqual(MorphColumnDrag.reveal(startsOpen: true, travel: -68, columnWidth: width), 0.75)
        XCTAssertEqual(MorphColumnDrag.reveal(startsOpen: true, travel: 50, columnWidth: width), 1)
        XCTAssertEqual(MorphColumnDrag.reveal(startsOpen: true, travel: -400, columnWidth: width), 0)
    }

    func testAReleasedColumnGoesWhereAFlickPointsAndOtherwiseToTheNearerSide() {
        // A slow release settles on the nearer side.
        XCTAssertTrue(MorphColumnDrag.settlesOpen(reveal: 0.6, speed: 0))
        XCTAssertFalse(MorphColumnDrag.settlesOpen(reveal: 0.4, speed: 40))
        // A flick decides, however far the column got.
        XCTAssertTrue(MorphColumnDrag.settlesOpen(reveal: 0.1, speed: 900))
        XCTAssertFalse(MorphColumnDrag.settlesOpen(reveal: 0.9, speed: -900))
    }

    func testChatExtraColumnWidthFoldsSidebarAndOverlaysPaneBeforeCrushingConversation() {
        let extra = MorphColumnLayout.chatListWidth
        // iPad Pro 11" portrait (834pt): 272 + 296 + 420 = 988 > 834, so navigation sidebar folds instead of crushing Chat.
        let ipad11 = MorphColumnLayout(width: 834, isSidebarPinned: true, isSidebarCalledUp: false, isPaneOpen: false, extraColumnWidth: extra)
        XCTAssertFalse(ipad11.sidebarFits)
        XCTAssertEqual(ipad11.sidebar, .hidden)

        // iPad Pro 13" portrait (1032pt): navigation sidebar fits without inspector, inspector overlays when opened.
        let ipad13Closed = MorphColumnLayout(width: 1032, isSidebarPinned: true, isSidebarCalledUp: false, isPaneOpen: false, extraColumnWidth: extra)
        XCTAssertTrue(ipad13Closed.sidebarFits)
        XCTAssertEqual(ipad13Closed.sidebar, .inline)
        let ipad13Open = MorphColumnLayout(width: 1032, isSidebarPinned: true, isSidebarCalledUp: false, isPaneOpen: true, extraColumnWidth: extra)
        XCTAssertFalse(ipad13Open.paneFits)
        XCTAssertEqual(ipad13Open.pane, .overlay)

        // iPad Pro 13" landscape (1366pt): all four columns fit comfortably.
        let ipad13Wide = MorphColumnLayout(width: 1366, isSidebarPinned: true, isSidebarCalledUp: false, isPaneOpen: true, extraColumnWidth: extra)
        XCTAssertTrue(ipad13Wide.paneFits)
        XCTAssertTrue(ipad13Wide.sidebarFits)
        XCTAssertEqual(ipad13Wide.sidebar, .inline)
        XCTAssertEqual(ipad13Wide.pane, .inline)
    }
}
