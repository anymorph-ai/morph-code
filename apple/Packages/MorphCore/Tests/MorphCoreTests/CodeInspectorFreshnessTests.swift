import XCTest
@testable import MorphCore

final class CodeInspectorFreshnessTests: XCTestCase {
    func testLogMustBelongToDisplayedCheckRun() {
        let check = CodeGitCheckRun(name: "build", status: "completed", conclusion: "failure", runId: 2)
        XCTAssertTrue(check.matchesLog(.init(ok: true, check: "build", runId: 2, log: "B")))
        XCTAssertFalse(check.matchesLog(.init(ok: true, check: "build", runId: 1, log: "A")))
        XCTAssertFalse(check.matchesLog(.init(ok: true, check: "build", log: "unknown")))
        XCTAssertFalse(check.matchesLog(.init(ok: true, check: "other", runId: 2, log: "other")))
        XCTAssertFalse(check.matchesLog(.init(ok: false, check: "build", runId: 2, log: "failed")))
    }

    func testHistoryIsScopedToWorktreeAndComparisonBase() {
        let first = CodeGitHistoryScope(projectId: "p", threadId: "a", base: "main")
        let scopes: Set<CodeGitHistoryScope> = [first,
            .init(projectId: "p", threadId: "b", base: "main"),
            .init(projectId: "p", threadId: "a", base: "release"),
            .init(projectId: "p", threadId: nil, base: "main"),
            .init(projectId: "p", threadId: "a")]
        XCTAssertEqual(scopes.count, 5)
    }
}
