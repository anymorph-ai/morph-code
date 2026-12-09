import XCTest
@testable import MorphCore

final class CodeRenderDeckTests: XCTestCase {
    private enum SampleInspectorTab: Hashable, Sendable {
        case preview, changes, artifacts, terminal
    }

    func testGenericKeepAliveDeckMountsLazilyAndKeepsVisitedKeysWarm() {
        var deck = MorphKeepAliveDeck(initialKey: SampleInspectorTab.preview)
        XCTAssertTrue(deck.isMounted(.preview, active: .preview))
        XCTAssertFalse(deck.isMounted(.terminal, active: .preview))

        // Before `onChange` calls `recordVisit`, the newly active tab must already report mounted and active.
        XCTAssertTrue(deck.isMounted(.terminal, active: .terminal))
        XCTAssertTrue(deck.isActive(.terminal, active: .terminal))
        XCTAssertTrue(deck.isMounted(.preview, active: .terminal))
        XCTAssertFalse(deck.isActive(.preview, active: .terminal))

        deck.recordVisit(.terminal)
        deck.recordVisit(.changes)
        XCTAssertTrue(deck.isMounted(.preview, active: .changes))
        XCTAssertTrue(deck.isMounted(.terminal, active: .changes))
        XCTAssertFalse(deck.isMounted(.artifacts, active: .changes))
        XCTAssertTrue(deck.isActive(.changes, active: .changes))
    }

    func testBoundedKeepAliveDeckEvictsLeastRecentlyUsedAndKeepsStableMountOrder() {
        var deck = MorphBoundedKeepAliveDeck<String>(capacity: 3, initialKey: "t1")
        XCTAssertEqual(deck.effectiveMountedKeys(active: "t1"), ["t1"])

        deck.recordVisit("t2")
        deck.recordVisit("t3")
        XCTAssertEqual(deck.mountedKeys, ["t1", "t2", "t3"])

        // Revisiting t1 refreshes recency without permuting mountedKeys order.
        deck.recordVisit("t1")
        XCTAssertEqual(deck.mountedKeys, ["t1", "t2", "t3"])

        // Visiting t4 evicts t2 (least recently used), keeping t1 and t3 in stable order.
        deck.recordVisit("t4")
        XCTAssertEqual(deck.mountedKeys, ["t1", "t3", "t4"])
        XCTAssertTrue(deck.isActive("t4", active: "t4"))
        XCTAssertFalse(deck.isActive("t1", active: "t4"))
    }

    func testBoundedKeepAliveDeckIncludesActiveKeyBeforeRecordVisitAndPrunesDeletedKeys() {
        var deck = MorphBoundedKeepAliveDeck<String>(capacity: 2, initialKey: "t1")
        XCTAssertEqual(deck.effectiveMountedKeys(active: "t2"), ["t1", "t2"])

        deck.recordVisit("t2")
        deck.prune(keeping: ["t2", "t3"], active: "t2")
        XCTAssertEqual(deck.mountedKeys, ["t2"])

        // Active key is preserved even if missing from the snapshot set transiently.
        deck.prune(keeping: [], active: "t2")
        XCTAssertEqual(deck.mountedKeys, ["t2"])

        deck.remove("t2")
        XCTAssertEqual(deck.mountedKeys, [])
    }

    func testCodeMessageRenderWindowSlicesTailAndExpandsForFindMatch() {
        let items = Array(0..<80)
        let initial = CodeMessageRenderWindow.visibleSlice(from: items, limit: 24)
        XCTAssertEqual(initial.hiddenCount, 56)
        XCTAssertEqual(Array(initial.visible), Array(56..<80))

        // Short conversations render in full without hidden messages.
        let short = CodeMessageRenderWindow.visibleSlice(from: Array(0..<10), limit: 24)
        XCTAssertEqual(short.hiddenCount, 0)
        XCTAssertEqual(Array(short.visible), Array(0..<10))

        // Expanding in-memory steps by revealStep up to totalCount.
        let next = CodeMessageRenderWindow.nextLimit(currentLimit: 24, totalCount: 80, step: 30)
        XCTAssertEqual(next, 54)
        XCTAssertEqual(CodeMessageRenderWindow.nextLimit(currentLimit: 54, totalCount: 80, step: 30), 80)

        // Find match at index 10 expands limit so index 10 is visible.
        let expandedForFind = CodeMessageRenderWindow.limitToInclude(index: 10, totalCount: 80, currentLimit: 24)
        XCTAssertEqual(expandedForFind, 70)
        let afterFind = CodeMessageRenderWindow.visibleSlice(from: items, limit: expandedForFind)
        XCTAssertEqual(afterFind.visible.first, 10)
        XCTAssertEqual(afterFind.hiddenCount, 10)
    }
}
