import XCTest
@testable import MorphCore

final class CodeTurnResumeTests: XCTestCase {
    private func message(_ content: String, role: String = "assistant") -> CodeMessage {
        CodeMessage(id: UUID().uuidString, threadId: "cth-1", role: role, content: content, createdAt: "2026-12-12T00:00:00Z")
    }

    func testStoppedAndFailedRepliesCountAsInterrupted() {
        XCTAssertTrue(message("작업을 중지했습니다.").isInterruptedTurn)
        XCTAssertTrue(message("Task stopped.").isInterruptedTurn)
        XCTAssertTrue(message("작업이 실패했습니다.\n\nnetwork").isInterruptedTurn)
        XCTAssertTrue(message("Task failed.\n\ntimeout").isInterruptedTurn)
        XCTAssertTrue(message("Task failed: timeout").isInterruptedTurn)
        XCTAssertFalse(message("Done. Task stopped.").isInterruptedTurn)
        XCTAssertFalse(message("Task stopped.", role: "user").isInterruptedTurn)
    }

    func testResumeOffersOnlyAfterAnInterruptedLastReplyWithAnEmptyIdleComposer() {
        let stopped = [message("hi", role: "user"), message("Task stopped.")]
        XCTAssertTrue(CodeTurnResume.isOffered(messages: stopped, composerText: "", hasAttachments: false, isBusy: false, isDictating: false))
        XCTAssertTrue(CodeTurnResume.isOffered(messages: stopped, composerText: " \n", hasAttachments: false, isBusy: false, isDictating: false))
        XCTAssertFalse(CodeTurnResume.isOffered(messages: stopped, composerText: "다른 거", hasAttachments: false, isBusy: false, isDictating: false))
        XCTAssertFalse(CodeTurnResume.isOffered(messages: stopped, composerText: "", hasAttachments: true, isBusy: false, isDictating: false))
        XCTAssertFalse(CodeTurnResume.isOffered(messages: stopped, composerText: "", hasAttachments: false, isBusy: true, isDictating: false))
        XCTAssertFalse(CodeTurnResume.isOffered(messages: stopped, composerText: "", hasAttachments: false, isBusy: false, isDictating: true))

        let answered = [message("hi", role: "user"), message("Done.")]
        XCTAssertFalse(CodeTurnResume.isOffered(messages: answered, composerText: "", hasAttachments: false, isBusy: false, isDictating: false))
        XCTAssertFalse(CodeTurnResume.isOffered(messages: [], composerText: "", hasAttachments: false, isBusy: false, isDictating: false))

        // A newer request after the stop means the member already moved on.
        let followed = stopped + [message("next", role: "user")]
        XCTAssertFalse(CodeTurnResume.isOffered(messages: followed, composerText: "", hasAttachments: false, isBusy: false, isDictating: false))
    }

    func testResumeSendsContinue() {
        XCTAssertEqual(CodeTurnResume.prompt, "continue")
    }
}
