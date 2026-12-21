import XCTest
@testable import MorphCore

final class CodePendingOutboxTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func item(
        id: String,
        thread: String,
        offset: TimeInterval,
        status: CodePendingOutboxStatus = .queued,
        nextRetryAt: Date? = nil,
        attemptCount: Int = 0
    ) -> CodePendingOutboxItem {
        CodePendingOutboxItem(
            id: id,
            threadId: thread,
            clientMessageId: "cmid-\(id)",
            prompt: "prompt \(id)",
            status: status,
            attemptCount: attemptCount,
            nextRetryAt: nextRetryAt,
            createdAt: base.addingTimeInterval(offset)
        )
    }

    func testRetryDelaySchedule() {
        XCTAssertEqual(CodeOutboxPolicy.retryDelay(forAttempt: -1), 0)
        XCTAssertEqual(CodeOutboxPolicy.retryDelay(forAttempt: 0), 0)
        XCTAssertEqual(CodeOutboxPolicy.retryDelay(forAttempt: 1), 2)
        XCTAssertEqual(CodeOutboxPolicy.retryDelay(forAttempt: 2), 4)
        XCTAssertEqual(CodeOutboxPolicy.retryDelay(forAttempt: 3), 8)
        XCTAssertEqual(CodeOutboxPolicy.retryDelay(forAttempt: 4), 16)
        XCTAssertEqual(CodeOutboxPolicy.retryDelay(forAttempt: 5), 30)
        XCTAssertEqual(CodeOutboxPolicy.retryDelay(forAttempt: 6), 60)
        XCTAssertEqual(CodeOutboxPolicy.retryDelay(forAttempt: 42), 60)
    }

    func testRetryableTransportErrors() {
        XCTAssertTrue(CodeOutboxPolicy.isRetryableTransportError(URLError(.notConnectedToInternet)))
        XCTAssertTrue(CodeOutboxPolicy.isRetryableTransportError(URLError(.timedOut)))
        XCTAssertTrue(CodeOutboxPolicy.isRetryableTransportError(URLError(.networkConnectionLost)))
        XCTAssertTrue(CodeOutboxPolicy.isRetryableTransportError(URLError(.cannotConnectToHost)))
        XCTAssertFalse(CodeOutboxPolicy.isRetryableTransportError(URLError(.cancelled)))
        XCTAssertFalse(CodeOutboxPolicy.isRetryableTransportError(CancellationError()))
        for code in [400, 401, 403, 404, 422] {
            XCTAssertFalse(CodeOutboxPolicy.isRetryableTransportError(SyncError.httpStatus(code, nil)), "\(code)")
        }
        for code in [408, 429, 502, 503, 504] {
            XCTAssertTrue(CodeOutboxPolicy.isRetryableTransportError(SyncError.httpStatus(code, nil)), "\(code)")
        }
        XCTAssertTrue(CodeOutboxPolicy.isRetryableTransportError(SyncError.httpStatus(409, "mac_offline")))
        XCTAssertFalse(CodeOutboxPolicy.isRetryableTransportError(SyncError.invalidPayload("bad")))
    }

    func testRecoverInFlightPreservesIdempotencyKey() {
        let now = base.addingTimeInterval(500)
        let sending = item(id: "a", thread: "t1", offset: 0, status: .sending, nextRetryAt: base, attemptCount: 2)
        let failed = item(id: "b", thread: "t2", offset: 1, status: .failed, attemptCount: 6)
        let recovered = CodeOutboxPolicy.recoverInFlightItems([sending, failed], now: now)
        XCTAssertEqual(recovered[0].status, .queued)
        XCTAssertNil(recovered[0].nextRetryAt)
        XCTAssertEqual(recovered[0].updatedAt, now)
        XCTAssertEqual(recovered[0].clientMessageId, "cmid-a")
        XCTAssertEqual(recovered[0].attemptCount, 2)
        XCTAssertEqual(recovered[1], failed)
    }

    func testReadyItemsKeepStrictPerThreadFIFO() {
        let now = base.addingTimeInterval(100)
        let a1 = item(id: "a1", thread: "A", offset: 0)
        let a2 = item(id: "a2", thread: "A", offset: 1)
        let b1 = item(id: "b1", thread: "B", offset: 2)
        let ready = CodeOutboxPolicy.readyItems(from: [b1, a2, a1], now: now, inFlightThreadIDs: [])
        XCTAssertEqual(ready.map(\.id), ["a1", "b1"])

        // A failed or backing-off head blocks newer items on its thread only.
        let failedHead = item(id: "a1", thread: "A", offset: 0, status: .failed)
        XCTAssertEqual(
            CodeOutboxPolicy.readyItems(from: [failedHead, a2, b1], now: now, inFlightThreadIDs: []).map(\.id),
            ["b1"]
        )
        let waitingHead = item(id: "a1", thread: "A", offset: 0, nextRetryAt: now.addingTimeInterval(5))
        XCTAssertEqual(
            CodeOutboxPolicy.readyItems(from: [waitingHead, a2, b1], now: now, inFlightThreadIDs: []).map(\.id),
            ["b1"]
        )
        let dueHead = item(id: "a1", thread: "A", offset: 0, nextRetryAt: now)
        XCTAssertEqual(
            CodeOutboxPolicy.readyItems(from: [dueHead, a2, b1], now: now, inFlightThreadIDs: ["B"]).map(\.id),
            ["a1"]
        )
    }

    func testRecordingFailureRetryableTerminalAndExhausted() {
        let now = base.addingTimeInterval(10)
        let fresh = item(id: "a", thread: "A", offset: 0, status: .sending)

        let retry = CodeOutboxPolicy.recordingFailure(for: fresh, errorMessage: "offline", retryable: true, now: now)
        XCTAssertEqual(retry.status, .queued)
        XCTAssertEqual(retry.attemptCount, 1)
        XCTAssertEqual(retry.lastError, "offline")
        XCTAssertEqual(retry.nextRetryAt, now.addingTimeInterval(2))
        XCTAssertEqual(retry.updatedAt, now)
        XCTAssertEqual(retry.clientMessageId, fresh.clientMessageId)

        let terminal = CodeOutboxPolicy.recordingFailure(for: fresh, errorMessage: "forbidden", retryable: false, now: now)
        XCTAssertEqual(terminal.status, .failed)
        XCTAssertNil(terminal.nextRetryAt)
        XCTAssertEqual(terminal.attemptCount, 1)

        let nearLimit = item(id: "a", thread: "A", offset: 0, status: .sending, attemptCount: CodeOutboxPolicy.maxAutomaticAttempts - 1)
        let exhausted = CodeOutboxPolicy.recordingFailure(for: nearLimit, errorMessage: "offline", retryable: true, now: now)
        XCTAssertEqual(exhausted.status, .failed)
        XCTAssertNil(exhausted.nextRetryAt)
        XCTAssertEqual(exhausted.attemptCount, CodeOutboxPolicy.maxAutomaticAttempts)
    }

    func testLocalStoreRoundTrip() throws {
        let store = try LocalStore()
        var first = CodePendingOutboxItem(
            id: "o1",
            threadId: "A",
            clientMessageId: "cmid-1",
            prompt: "hello",
            model: "gpt-5",
            reasoningEffort: "high",
            accessMode: "full",
            images: [CodeImageAttachment(id: "img", name: "a.png", dataBase64: "AA==")],
            inputSource: .voice,
            kind: .steer,
            createdAt: base.addingTimeInterval(1)
        )
        let second = item(id: "o0", thread: "B", offset: 0)
        try store.saveCodePendingOutboxItem(first)
        try store.saveCodePendingOutboxItem(second)
        XCTAssertEqual(try store.loadCodePendingOutboxItems(), [second, first])

        first = CodeOutboxPolicy.recordingFailure(for: first, errorMessage: "offline", retryable: true, now: base.addingTimeInterval(5))
        try store.saveCodePendingOutboxItem(first)
        let loaded = try store.loadCodePendingOutboxItems()
        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(loaded.last, first)

        try store.deleteCodePendingOutboxItem(id: "o0")
        XCTAssertEqual(try store.loadCodePendingOutboxItems().map(\.id), ["o1"])

        try store.clearCodeCache()
        XCTAssertTrue(try store.loadCodePendingOutboxItems().isEmpty)
    }
}
