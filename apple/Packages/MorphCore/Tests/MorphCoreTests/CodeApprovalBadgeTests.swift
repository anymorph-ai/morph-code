import XCTest
@testable import MorphCore

final class CodeApprovalBadgeTests: XCTestCase {
    private func approval(_ id: String, thread: String, status: String = "pending") -> CodeApproval {
        CodeApproval(
            id: id,
            threadId: thread,
            projectId: "proj",
            memberId: "aaron",
            target: .cloud,
            actionKind: "send_customer_message",
            title: "Slack 메시지 발송",
            summary: "",
            payload: "{}",
            allowThreadAllowed: false,
            status: status,
            createdAt: "2026-12-10T07:18:21Z"
        )
    }

    func testCountsOnlyPendingApprovalsOfListedThreads() {
        let approvals = [
            approval("a1", thread: "listed"),
            approval("a2", thread: "listed", status: "allowed"),
            approval("a3", thread: "archived"),
            approval("a4", thread: "archived"),
            approval("a5", thread: "unknown"),
        ]
        XCTAssertEqual(approvals.pendingCount(inThreads: ["listed"]), 1)
    }

    func testArchivedThreadApprovalsDoNotCount() {
        let approvals = [approval("a1", thread: "archived"), approval("a2", thread: "archived")]
        XCTAssertEqual(approvals.pendingCount(inThreads: []), 0)
    }
}
