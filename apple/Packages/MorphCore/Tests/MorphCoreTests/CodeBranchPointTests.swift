import XCTest
@testable import MorphCore

final class CodeBranchPointTests: XCTestCase {
    private func msg(_ id: String, _ role: String) -> CodeMessage {
        CodeMessage(id: id, threadId: "t1", role: role, content: id, createdAt: "x")
    }

    private var conversation: [CodeMessage] {
        [msg("u1", "user"), msg("a1", "assistant"), msg("u2", "user"), msg("a2", "assistant")]
    }

    func testEveryMessageBranchesWhenNoTurnRuns() {
        XCTAssertEqual(CodeBranchPoint.unfinishedMessageIds(in: conversation, isRunning: false, runningRequestId: nil, requestPending: false), [])
    }

    func testTheRunningRequestAndWhatFollowsItAreUnfinished() {
        let messages = conversation + [msg("u3", "user"), msg("t3", "assistant")]
        XCTAssertEqual(
            CodeBranchPoint.unfinishedMessageIds(in: messages, isRunning: true, runningRequestId: "u3", requestPending: false),
            ["u3", "t3"]
        )
    }

    func testARunStartedElsewhereRunsOnTheLatestRequest() {
        let messages = conversation + [msg("u3", "user")]
        XCTAssertEqual(
            CodeBranchPoint.unfinishedMessageIds(in: messages, isRunning: true, runningRequestId: nil, requestPending: false),
            ["u3"]
        )
    }

    func testARequestTheServerHasNotStoredLeavesTheStoredConversationFinished() {
        XCTAssertEqual(
            CodeBranchPoint.unfinishedMessageIds(in: conversation, isRunning: true, runningRequestId: nil, requestPending: true),
            []
        )
    }

    func testARequestIdOutsideTheLoadedMessagesFallsBackToTheLatestRequest() {
        let messages = conversation + [msg("u3", "user")]
        XCTAssertEqual(
            CodeBranchPoint.unfinishedMessageIds(in: messages, isRunning: true, runningRequestId: "older-page", requestPending: false),
            ["u3"]
        )
    }
}
