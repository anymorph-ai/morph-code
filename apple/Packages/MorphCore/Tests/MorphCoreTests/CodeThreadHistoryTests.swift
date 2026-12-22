import XCTest
@testable import MorphCore

final class CodeThreadHistoryTests: XCTestCase {
    private typealias Location = CodeThreadHistory.Location
    private let a = Location.thread("a")
    private let b = Location.thread("b")
    private let c = Location.thread("c")

    func testFirstSwitchFromRestoredSelectionAndRoundTrip() {
        var history = CodeThreadHistory()
        history.visit(b, from: a)
        XCTAssertEqual(history.move(.back, from: b), a)
        XCTAssertNil(history.move(.back, from: a))
        history.visit(a, from: a)
        XCTAssertEqual(history.move(.forward, from: a), b)
        XCTAssertNil(history.move(.forward, from: b))
    }

    func testVisitOrderIncludesRevisitsAndNewBranchDropsForward() {
        var history = CodeThreadHistory()
        history.visit(b, from: a)
        history.visit(a, from: b)
        XCTAssertEqual(history.move(.back, from: a), b)
        XCTAssertEqual(history.move(.back, from: b), a)
        history.visit(c, from: a)
        XCTAssertNil(history.move(.forward, from: c))
        XCTAssertEqual(history.move(.back, from: c), a)
    }

    func testUnavailableAndRepeatedCurrentAreSkippedInBothButtonAndAction() {
        var history = CodeThreadHistory()
        history.visit(b, from: a)
        history.visit(c, from: b)
        history.visit(b, from: c)
        let available: (Location) -> Bool = { [c] in $0 != c }
        XCTAssertEqual(history.target(.back, from: b, isAvailable: available), a)
        XCTAssertEqual(history.move(.back, from: b, isAvailable: available), a)
        XCTAssertNil(history.target(.forward, from: a, isAvailable: { _ in false }))
        XCTAssertEqual(history.move(.forward, from: a), b)
        XCTAssertNil(history.move(.forward, from: b))
    }

    func testDraftRoundTripAndCreationDoesNotInsertEmptyComposer() {
        let draft = Location.draft(.init(projectId: "p", mode: .worktree), baseBranch: "main",
                                    model: "auto", effort: .medium, access: .plan)
        var history = CodeThreadHistory()
        history.visit(draft, from: a)
        XCTAssertEqual(history.move(.back, from: draft), a)
        XCTAssertEqual(history.move(.forward, from: a), draft)
        // Sending replaces the draft in place; unlike opening another thread it isn't a visit.
        history.finishDraft()
        XCTAssertEqual(history.move(.back, from: b), a)
        XCTAssertEqual(history.move(.forward, from: a), b)
    }

    func testChangingDraftProjectDoesNotCreateAnotherCopyOfTheSameComposer() {
        let first = Location.draft(.init(projectId: "p", mode: .local), baseBranch: nil,
                                   model: "auto", effort: .medium, access: .plan)
        let second = Location.draft(.init(projectId: "q", mode: .cloud), baseBranch: nil,
                                    model: "auto", effort: .medium, access: .plan)
        var history = CodeThreadHistory()
        history.visit(first, from: a)
        history.visit(second, from: first)
        history.visit(b, from: second)
        XCTAssertEqual(history.move(.back, from: b), second)
        history.finishDraft()
        XCTAssertNil(history.move(.forward, from: c))
        XCTAssertEqual(history.move(.back, from: c), a)
    }
}
