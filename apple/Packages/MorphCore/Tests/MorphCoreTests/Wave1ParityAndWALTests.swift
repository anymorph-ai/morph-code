import Foundation
import XCTest
@testable import MorphCore

private final class Wave1URLStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest, Data) -> (Int, [String: String], Data))?
    nonisolated(unsafe) static var capturedRequests: [(request: URLRequest, body: Data)] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                body.append(buf, count: n)
            }
            stream.close()
        }
        Self.capturedRequests.append((request, body))
        let (status, headers, data) = Self.handler?(request, body) ?? (200, ["Content-Type": "application/json"], Data("{}".utf8))
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class Wave1ParityAndWALTests: XCTestCase {
    override func invokeTest() {
        MorphLocalization.withLanguage(.en) { super.invokeTest() }
    }
    private var stubSession: URLSession!

    override func setUp() {
        super.setUp()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Wave1URLStub.self]
        stubSession = URLSession(configuration: config)
        Wave1URLStub.handler = nil
        Wave1URLStub.capturedRequests = []
    }

    // MARK: - 1. LocalStore WAL Concurrent Reads + Async FTS5 + Drafts

    func testConcurrentWALReadsDuringHeavyWrites() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("morph-wal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbPath = dir.appendingPathComponent("wal.sqlite3").path
        let store = try LocalStore(path: dbPath)

        let project = CodeProject(
            id: "p-wal",
            memberId: "aaron",
            name: "morph",
            workspacePath: "/Users/aaron/project/morph",
            createdAt: "2026-12-01T00:00:00Z",
            updatedAt: "2026-12-01T00:00:00Z"
        )
        let seedThread = CodeThread(
            id: "th-seed",
            projectId: "p-wal",
            memberId: "aaron",
            title: "WAL 동시성 검증",
            model: "claude/claude-opus-5-5",
            provider: "claude",
            executionTarget: .cloud,
            branch: "feat/wal-split",
            status: "idle",
            createdAt: "2026-12-01T00:00:00Z",
            updatedAt: "2026-12-01T00:00:00Z"
        )
        let seedSnapshot = MorphCodeStateSnapshot(
            memberId: "aaron",
            projects: [project],
            threads: [seedThread],
            approvals: [],
            artifacts: [],
            plugins: [],
            accounts: []
        )
        try store.cacheCodeState(seedSnapshot)
        try store.cacheCodeMessages(
            [CodeMessage(id: "m-seed", threadId: "th-seed", role: "user", content: "WAL reader isolation check", createdAt: "2026-12-01T00:00:01Z")],
            threadId: "th-seed"
        )
        try store.saveCodeDraft(key: "th-seed", text: "초안 텍스트")

        final class ErrorCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [Error] = []
            func append(_ error: Error) {
                lock.lock()
                items.append(error)
                lock.unlock()
            }
            var all: [Error] {
                lock.lock()
                defer { lock.unlock() }
                return items
            }
        }
        let group = DispatchGroup()
        let errorCollector = ErrorCollector()

        // Concurrent writer bursts
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            for i in 0..<25 {
                let t = CodeThread(
                    id: "th-\(i)",
                    projectId: "p-wal",
                    memberId: "aaron",
                    title: "스레드 \(i)",
                    model: "claude/claude-opus-5-5",
                    provider: "claude",
                    executionTarget: .cloud,
                    status: "idle",
                    createdAt: "2026-12-01T00:00:00Z",
                    updatedAt: "2026-12-01T00:00:\(String(format: "%02d", i))Z"
                )
                let snap = MorphCodeStateSnapshot(
                    memberId: "aaron",
                    projects: [project],
                    threads: [seedThread, t],
                    approvals: [],
                    artifacts: [],
                    plugins: [],
                    accounts: []
                )
                store.cacheCodeStateAsync(snap)
                store.cacheCodeMessagesAsync(
                    [CodeMessage(id: "m-\(i)", threadId: "th-\(i)", role: "assistant", content: "concurrent payload \(i)", createdAt: "2026-12-01T00:00:02Z")],
                    threadId: "th-\(i)"
                )
                store.indexCodeThreadsAsync([t])
                store.saveCodeDraftAsync(key: "th-\(i)", text: "draft \(i)")
            }
        }

        // Concurrent readers hitting the dedicated SQLITE_OPEN_READONLY connection
        for _ in 0..<4 {
            group.enter()
            DispatchQueue.global(qos: .userInteractive).async {
                defer { group.leave() }
                for _ in 0..<40 {
                    do {
                        let cached = try store.cachedCodeState()
                        XCTAssertNotNil(cached)
                        let msgs = try store.cachedCodeMessages(threadId: "th-seed")
                        XCTAssertEqual(msgs.count, 1)
                        let codeHits = try store.searchCode(query: "WAL")
                        XCTAssertFalse(codeHits.isEmpty)
                        let draft = try store.loadCodeDraft(key: "th-seed")
                        XCTAssertEqual(draft, "초안 텍스트")
                    } catch {
                        errorCollector.append(error)
                    }
                }
            }
        }

        XCTAssertEqual(group.wait(timeout: .now() + 15), .success)
        store.flushAsyncWrites()
        XCTAssertTrue(errorCollector.all.isEmpty, "Unexpected concurrent WAL errors: \(errorCollector.all)")
    }

    func testCodeDraftPersistenceAndDeletionAcrossRestart() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("morph-drafts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbPath = dir.appendingPathComponent("drafts.sqlite3").path

        do {
            let store = try LocalStore(path: dbPath)
            store.saveCodeDraftAsync(key: "th-1", text: "첫 번째 초안")
            store.saveCodeDraftAsync(key: "th-1", text: "최종 초안")
            store.saveCodeDraftAsync(key: "th-2", text: "두 번째 초안")
            store.flushAsyncWrites()
            XCTAssertEqual(try store.loadCodeDraft(key: "th-1"), "최종 초안")
            XCTAssertEqual(try store.loadAllCodeDrafts(), ["th-1": "최종 초안", "th-2": "두 번째 초안"])
        }

        // Reopen database to verify persistence across restarts
        let reopened = try LocalStore(path: dbPath)
        XCTAssertEqual(try reopened.loadAllCodeDrafts(), ["th-1": "최종 초안", "th-2": "두 번째 초안"])

        // Saving empty text deletes the row
        reopened.saveCodeDraftAsync(key: "th-1", text: "")
        reopened.flushAsyncWrites()
        XCTAssertNil(try reopened.loadCodeDraft(key: "th-1"))
        XCTAssertEqual(try reopened.loadAllCodeDrafts(), ["th-2": "두 번째 초안"])
    }

    func testAsyncFTS5IndexingAndForgetCodeThreadAsync() throws {
        let store = try LocalStore(path: ":memory:")
        let thread = CodeThread(
            id: "th-async",
            projectId: "p-1",
            memberId: "aaron",
            title: "비동기 FTS5 색인",
            model: "claude/claude-opus-5-5",
            provider: "claude",
            executionTarget: .local,
            status: "idle",
            createdAt: "2026-12-01T00:00:00Z",
            updatedAt: "2026-12-01T00:00:00Z"
        )
        let msg = CodeMessage(
            id: "msg-async-1",
            threadId: "th-async",
            role: "assistant",
            content: "Dedicated WAL reader eliminates MainActor stalls.",
            createdAt: "2026-12-01T00:00:05Z"
        )
        store.indexCodeThreadsAsync([thread])
        store.indexCodeMessagesAsync(threadId: "th-async", projectId: "p-1", threadTitle: thread.title, messages: [msg])
        store.saveCodeDraftAsync(key: "th-async", text: "임시 초안")
        store.flushAsyncWrites()

        XCTAssertEqual(try store.searchCode(query: "MainActor").map(\.id), ["msg-async-1"])
        XCTAssertEqual(try store.searchCode(query: "비동기").map(\.id), ["th-async"])
        XCTAssertEqual(try store.loadCodeDraft(key: "th-async"), "임시 초안")

        store.forgetCodeThreadAsync(threadId: "th-async")
        store.flushAsyncWrites()

        XCTAssertTrue(try store.searchCode(query: "MainActor").isEmpty)
        XCTAssertTrue(try store.searchCode(query: "비동기").isEmpty)
        XCTAssertNil(try store.loadCodeDraft(key: "th-async"))
    }

    // MARK: - 2. Domain Models, CodeTurnSummary & ActionPolicy

    func testNewCodeThreadAndTurnBlockModelsDecodeAndHelpersWork() throws {
        let json = """
        {
          "id": "th-99",
          "projectId": "p-1",
          "memberId": "aaron",
          "title": "PR 감시 테스트",
          "model": "claude/claude-opus-5-5",
          "provider": "claude",
          "executionTarget": "cloud",
          "status": "idle",
          "unreadCount": 0,
          "settledAt": "2026-12-01T10:00:00Z",
          "snoozedUntil": "2099-01-01T00:00:00Z",
          "parentThreadId": "th-parent",
          "linkedPrs": [
            {"number": 41, "repo": "anymorph/morph", "url": "https://github.com/anymorph/morph/pull/41", "title": "Old PR", "state": "merged"},
            {"number": 42, "repo": "anymorph/morph", "url": "https://github.com/anymorph/morph/pull/42", "title": "Active PR", "state": "open", "checksState": "pending", "reviewDecision": "APPROVED", "headSha": "abc123", "watched": true, "watchUntil": "merge"},
            {"number": 43, "url": "https://github.com/anymorph/morph/pull/43"}
          ],
          "linkedIssues": [
            {"key": "ENG-7001", "title": "T3 Code parity", "url": "https://linear.app/anymorph/issue/ENG-7001", "provider": "linear", "state": "In Progress"},
            {"key": "ENG-7002", "title": "Omit empty url"}
          ],
          "createdAt": "2026-12-01T00:00:00Z",
          "updatedAt": "2026-12-01T00:00:00Z"
        }
        """
        let thread = try JSONDecoder().decode(CodeThread.self, from: Data(json.utf8))
        XCTAssertTrue(thread.isSettled)
        XCTAssertTrue(thread.isSnoozed)
        XCTAssertEqual(thread.parentThreadId, "th-parent")
        XCTAssertEqual(thread.primaryLinkedPR?.number, 42)
        XCTAssertEqual(thread.primaryLinkedPR?.watched, true)
        XCTAssertEqual(thread.linkedIssues?.first?.key, "ENG-7001")

        var pastSnooze = thread
        pastSnooze.snoozedUntil = "2020-01-01T00:00:00Z"
        XCTAssertFalse(pastSnooze.isSnoozed)

        let htmlBlockJSON = #"{"id":"b-html","kind":"html_preview","html":"<div>chart</div>","previewTitle":"매출 차트","previewHeight":320,"status":"running"}"#
        let htmlBlock = try JSONDecoder().decode(CodeTurnBlock.self, from: Data(htmlBlockJSON.utf8))
        XCTAssertTrue(htmlBlock.isHTMLPreview)
        XCTAssertEqual(htmlBlock.previewTitle, "매출 차트")
        XCTAssertEqual(htmlBlock.previewHeight, 320)
        XCTAssertEqual(CodeTurnSummary.liveStatus(entries: [htmlBlock], approval: nil), "Rendering preview · 매출 차트")
        XCTAssertEqual(CodeTurnSummary.activity([htmlBlock], approval: nil), "Rendering preview · 매출 차트")
        XCTAssertTrue(CodeTurnSummary.workItems([htmlBlock]).isEmpty)

        // Go wire format uses `title` and `height` on html_preview blocks
        let goHTMLBlockJSON = #"{"id":"b-html-go","kind":"html_preview","title":"분기 비교","html":"<div>go</div>","height":420,"status":"done"}"#
        let goHTMLBlock = try JSONDecoder().decode(CodeTurnBlock.self, from: Data(goHTMLBlockJSON.utf8))
        XCTAssertEqual(goHTMLBlock.previewTitle, "분기 비교")
        XCTAssertEqual(goHTMLBlock.previewHeight, 420)

        let secretBlockJSON = #"{"id":"b-sec","kind":"secret_request","secretLabel":"Linear API Key","secretReason":"이슈 동기화","status":"pending"}"#
        let secretBlock = try JSONDecoder().decode(CodeTurnBlock.self, from: Data(secretBlockJSON.utf8))
        XCTAssertTrue(secretBlock.isSecretRequest)
        XCTAssertEqual(secretBlock.secretLabel, "Linear API Key")
        XCTAssertEqual(CodeTurnSummary.liveStatus(entries: [secretBlock], approval: nil), "Waiting for secret · Linear API Key")
        XCTAssertEqual(CodeTurnSummary.activity([secretBlock], approval: nil), "Waiting for secret · Linear API Key")

        // Fallback liveStatus defaults to English ("Working..")
        XCTAssertEqual(CodeTurnSummary.liveStatus(entries: [], approval: nil), "Working..")

        // CodeLiveTimeline handles html_preview & secret_request events
        var timeline = CodeLiveTimeline()
        timeline.apply(CodeStreamEvent(type: "html_preview", threadId: "th-99", block: htmlBlock))
        timeline.apply(CodeStreamEvent(type: "secret_request", threadId: "th-99", block: secretBlock))
        XCTAssertEqual(timeline.entries.map(\.id), ["b-html", "b-sec"])
    }

    // MARK: - 3. Transport & SyncEngine Endpoints

    func testWave1TransportEndpointsAndMultiMacHeader() async throws {
        let sampleThreadJSON = #"{"id":"th-1","projectId":"p-1","memberId":"aaron","title":"Updated","model":"m","provider":"claude","executionTarget":"cloud","status":"idle","unreadCount":0,"createdAt":"x","updatedAt":"y"}"#
        let sampleChildJSON = #"{"id":"th-child","projectId":"p-1","memberId":"aaron","title":"Child","model":"m","provider":"claude","executionTarget":"cloud","status":"running","unreadCount":0,"parentThreadId":"th-1","createdAt":"x","updatedAt":"y"}"#
        let sampleScheduleJSON = #"{"id":"sch-1","memberId":"aaron","title":"One-shot","prompt":"check","projectId":"p-1","rrule":"","timezone":"Asia/Seoul","model":"m","enabled":true,"runs":[],"createdAt":"x","updatedAt":"y"}"#

        Wave1URLStub.handler = { req, _ in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/v1/code/auth/direct-token") {
                return (200, ["Content-Type": "application/json"], Data(#"{"baseUrl":"https://broker.test","token":"dtok","expiresAt":"2026-12-02T00:00:00Z"}"#.utf8))
            }
            if path.hasSuffix("/v1/code/threads/th-1/regenerate-title") {
                return (200, ["Content-Type": "application/json"], Data(#"{"thread":\#(sampleThreadJSON)}"#.utf8))
            }
            if path.hasSuffix("/v1/code/threads/th-1/delegate") {
                return (200, ["Content-Type": "application/json"], Data(#"{"thread":\#(sampleChildJSON)}"#.utf8))
            }
            if path.hasSuffix("/v1/code/threads/th-1/children") {
                return (200, ["Content-Type": "application/json"], Data(#"{"children":[{"thread":\#(sampleChildJSON),"status":"running","latestSummary":"working"}]}"#.utf8))
            }
            if path.hasSuffix("/v1/code/threads/th-child/merge-back") {
                return (200, ["Content-Type": "application/json"], Data(#"{"ok":true}"#.utf8))
            }
            if path.hasSuffix("/v1/code/threads/th-1/watch-pr") {
                return (200, ["Content-Type": "application/json"], Data(#"{"thread":\#(sampleThreadJSON)}"#.utf8))
            }
            if path.hasSuffix("/v1/code/threads/th-1/pr-guide") {
                return (200, ["Content-Type": "application/json"], Data(#"{"guide":{"headSha":"abc","summary":"Looks good","why":"Stabilize sync","keyFiles":["SyncEngine.swift"],"risks":["Low"],"verification":"swift test","updatedAt":"2026-12-01T00:00:00Z"}}"#.utf8))
            }
            if path.hasSuffix("/v1/code/threads/th-1") {
                return (200, ["Content-Type": "application/json"], Data(#"{"thread":\#(sampleThreadJSON)}"#.utf8))
            }
            if path.hasSuffix("/v1/code/events") {
                return (200, ["Content-Type": "text/event-stream"], Data("event: changed\ndata: {\"type\":\"changed\"}\n\ndata: {\"type\":\"pr_updated\"}\n\n".utf8))
            }
            if path.hasSuffix("/v1/code/schedules") {
                return (200, ["Content-Type": "application/json"], Data(#"{"schedule":\#(sampleScheduleJSON)}"#.utf8))
            }
            if path.hasSuffix("/v1/code/state") {
                return (200, ["Content-Type": "application/json"], Data(#"{"memberId":"aaron","projects":[],"threads":[],"approvals":[],"artifacts":[],"plugins":[],"accounts":[]}"#.utf8))
            }
            return (404, ["Content-Type": "application/json"], Data(#"{"error":"not_found"}"#.utf8))
        }

        let transport = URLSessionMorphTransport(
            baseURL: URL(string: "https://morph.test")!,
            token: "tok",
            memberId: "aaron",
            session: stubSession,
            selectedMacId: "mac-studio-1"
        )
        let store = try LocalStore(path: ":memory:")
        let engine = SyncEngine(store: store, transport: transport)

        _ = try await engine.settleCodeThread(threadId: "th-1", settled: true)
        let settleBody = try XCTUnwrap(JSONSerialization.jsonObject(with: Wave1URLStub.capturedRequests.last!.body) as? [String: Any])
        XCTAssertEqual(settleBody["settled"] as? Bool, true)

        _ = try await engine.snoozeCodeThread(threadId: "th-1", until: nil)
        let snoozeBody = try XCTUnwrap(JSONSerialization.jsonObject(with: Wave1URLStub.capturedRequests.last!.body) as? [String: Any])
        XCTAssertTrue(snoozeBody["snoozedUntil"] is NSNull)

        _ = try await engine.regenerateCodeThreadTitle(threadId: "th-1")
        XCTAssertEqual(Wave1URLStub.capturedRequests.last?.request.httpMethod, "POST")

        let child = try await engine.delegateCodeTask(parentThreadId: "th-1", prompt: "Audit", worktree: true, model: "m", effort: "high", accessMode: "default_permissions")
        XCTAssertEqual(child.id, "th-child")
        let delegateBody = try XCTUnwrap(JSONSerialization.jsonObject(with: Wave1URLStub.capturedRequests.last!.body) as? [String: Any])
        XCTAssertEqual(delegateBody["brief"] as? String, "Audit")

        let children = try await engine.fetchCodeChildThreads(parentThreadId: "th-1")
        XCTAssertEqual(children.map(\.id), ["th-child"])

        try await engine.mergeBackCodeThread(sourceThreadId: "th-child", targetThreadId: "th-1")
        XCTAssertTrue(Wave1URLStub.capturedRequests.last?.request.url?.path.hasSuffix("/merge-back") == true)

        _ = try await engine.watchCodePR(threadId: "th-1", url: "https://github.com/anymorph/morph/pull/42", repo: "anymorph/morph", number: 42, until: "merge")
        XCTAssertEqual(Wave1URLStub.capturedRequests.last?.request.httpMethod, "POST")

        _ = try await engine.unwatchCodePR(threadId: "th-1", url: "https://github.com/anymorph/morph/pull/42", number: 42)
        XCTAssertEqual(Wave1URLStub.capturedRequests.last?.request.httpMethod, "DELETE")

        let guideGet = try await engine.fetchCodePRGuide(threadId: "th-1", generate: false)
        XCTAssertEqual(guideGet.headSha, "abc")
        XCTAssertEqual(guideGet.why, "Stabilize sync")
        XCTAssertEqual(guideGet.highlights, ["SyncEngine.swift"])
        XCTAssertEqual(guideGet.generatedAt, "2026-12-01T00:00:00Z")
        XCTAssertEqual(Wave1URLStub.capturedRequests.last?.request.httpMethod, "GET")

        let guidePost = try await engine.fetchCodePRGuide(threadId: "th-1", generate: true)
        XCTAssertEqual(guidePost.summary, "Looks good")
        XCTAssertEqual(Wave1URLStub.capturedRequests.last?.request.httpMethod, "POST")

        var ssePayloads: [String] = []
        for try await payload in engine.streamCodeEvents() {
            ssePayloads.append(payload)
        }
        XCTAssertEqual(ssePayloads, [#"{"type":"changed"}"#, #"{"type":"pr_updated"}"#])

        _ = try await engine.createOneShotCodeSchedule(title: "One-shot", prompt: "check", projectId: "p-1", afterSeconds: 300)
        let schedBody = try XCTUnwrap(JSONSerialization.jsonObject(with: Wave1URLStub.capturedRequests.last!.body) as? [String: Any])
        XCTAssertEqual(schedBody["afterSeconds"] as? Int, 300)

        // Short timeout probe for fetchLocalCodeState (8s)
        _ = try await engine.fetchLocalCodeState(timeoutInterval: 8)
        XCTAssertEqual(Wave1URLStub.capturedRequests.last?.request.timeoutInterval, 8)
        XCTAssertEqual(Wave1URLStub.capturedRequests.last?.request.value(forHTTPHeaderField: "x-morph-mac-id"), "mac-studio-1")
    }

    func testLegacyPRGuideFallbackDecode() throws {
        let legacyGuide = try JSONDecoder().decode(
            CodePRGuide.self,
            from: Data(#"{"summary":"ok","highlights":["a.swift"],"generatedAt":"2026-12-01"}"#.utf8)
        )
        XCTAssertEqual(legacyGuide.highlights, ["a.swift"])
        XCTAssertEqual(legacyGuide.generatedAt, "2026-12-01")
    }
}
