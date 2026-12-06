import XCTest
@testable import MorphCore

/// Serves canned responses to URLSession.shared so the real HTTP transport can be exercised.
private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var responses: [String: (status: Int, body: String)] = [:]
    /// Optional ordered outcomes per path (for testing transient failures followed by recovery).
    nonisolated(unsafe) static var responseQueue: [String: [Result<(status: Int, body: String), Error>]] = [:]
    nonisolated(unsafe) static var callCounts: [String: Int] = [:]
    nonisolated(unsafe) static var recordedBodies: [String: Data] = [:]
    /// Request headers by full URL, to see which host received which credentials.
    nonisolated(unsafe) static var recordedHeaders: [String: [String: String]] = [:]
    /// Request methods by full URL.
    nonisolated(unsafe) static var recordedMethods: [String: String] = [:]

    override class func canInit(with request: URLRequest) -> Bool {
        ["stub.morph.test", "images.example.test"].contains(request.url?.host ?? "")
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let path = request.url?.path ?? ""
        Self.recordedHeaders[request.url?.absoluteString ?? ""] = request.allHTTPHeaderFields ?? [:]
        Self.recordedMethods[request.url?.absoluteString ?? ""] = request.httpMethod ?? "GET"
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            stream.close()
            Self.recordedBodies[path] = data
        } else if let body = request.httpBody {
            Self.recordedBodies[path] = body
        }
        Self.callCounts[path, default: 0] += 1
        if var queued = Self.responseQueue[path], !queued.isEmpty {
            let next = queued.removeFirst()
            Self.responseQueue[path] = queued
            switch next {
            case .failure(let error):
                client?.urlProtocol(self, didFailWithError: error)
                return
            case .success(let canned):
                let response = HTTPURLResponse(url: request.url!, statusCode: canned.status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(canned.body.utf8))
                client?.urlProtocolDidFinishLoading(self)
                return
            }
        }
        let canned = Self.responses[path] ?? (404, #"{"error":"not_found"}"#)
        let response = HTTPURLResponse(url: request.url!, statusCode: canned.status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(canned.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class URLSessionTransportTests: XCTestCase {
    override func setUp() {
        super.setUp()
        URLProtocol.registerClass(StubURLProtocol.self)
        StubURLProtocol.responses = [:]
        StubURLProtocol.responseQueue = [:]
        StubURLProtocol.callCounts = [:]
        StubURLProtocol.recordedBodies = [:]
        StubURLProtocol.recordedHeaders = [:]
        StubURLProtocol.recordedMethods = [:]
    }

    override func tearDown() {
        URLProtocol.unregisterClass(StubURLProtocol.self)
        super.tearDown()
    }

    /// An answer can show an image from any host, such as a README badge. The Morph token and member go only to
    /// the transport's own server; another host gets a plain request.
    func testFetchRawDataSendsTheTokenOnlyToItsOwnServer() async throws {
        StubURLProtocol.responses["/v1/code/artifacts/art-1/content"] = (200, "own")
        StubURLProtocol.responses["/badge.png"] = (200, "badge")
        let transport = URLSessionMorphTransport(baseURL: URL(string: "https://stub.morph.test")!, token: "secret-token", memberId: "aaron")

        let own = try await transport.fetchRawData(path: "/v1/code/artifacts/art-1/content")
        let badge = try await transport.fetchRawData(path: "https://images.example.test/badge.png")

        XCTAssertEqual(String(decoding: own, as: UTF8.self), "own")
        XCTAssertEqual(String(decoding: badge, as: UTF8.self), "badge")
        let ownHeaders = try XCTUnwrap(StubURLProtocol.recordedHeaders["https://stub.morph.test/v1/code/artifacts/art-1/content"])
        XCTAssertEqual(ownHeaders["Authorization"], "Bearer secret-token")
        XCTAssertEqual(ownHeaders["X-Morph-Member"], "aaron")
        let foreignHeaders = try XCTUnwrap(StubURLProtocol.recordedHeaders["https://images.example.test/badge.png"])
        XCTAssertNil(foreignHeaders["Authorization"])
        XCTAssertNil(foreignHeaders["X-Morph-Member"])
    }

    /// A thread asks the server for a worktree only when the member picked one.
    func testCreateCodeThreadAsksForAWorktreeOnlyWhenPicked() async throws {
        StubURLProtocol.responses["/v1/code/threads"] = (
            201,
            #"{"thread":{"id":"cth-1","projectId":"p1","memberId":"aaron","title":"새 작업","model":"codex/gpt-6.2-astra","provider":"codex","executionTarget":"local","branch":"morph/1129-201500","worktreePath":"/Users/aaron/project/morph/.worktrees/morph-1129-201500","status":"idle","unreadCount":0,"createdAt":"2026-11-29T00:00:00Z","updatedAt":"2026-11-29T00:00:00Z"}}"#
        )
        let transport = URLSessionMorphTransport(baseURL: URL(string: "https://stub.morph.test")!, token: "t", memberId: "aaron")

        let thread = try await transport.createCodeThread(projectId: "p1", title: "새 작업", model: "codex/gpt-6.2-astra", executionTarget: .local, worktree: true)
        XCTAssertEqual(thread.branch, "morph/1129-201500")
        let picked = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.recordedBodies["/v1/code/threads"])) as? [String: Any])
        XCTAssertEqual(picked["worktree"] as? Bool, true)

        _ = try await transport.createCodeThread(projectId: "p1", title: "새 작업", model: "codex/gpt-6.2-astra", executionTarget: .local)
        let plain = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.recordedBodies["/v1/code/threads"])) as? [String: Any])
        XCTAssertEqual(plain["worktree"] as? Bool, false)
        XCTAssertNil(plain["baseBranch"])

        // A cloud thread of a Mac project starts from the branch the Mac has checked out.
        _ = try await transport.createCodeThread(projectId: "p2", title: "새 작업", model: "codex/gpt-6.2-astra", executionTarget: .cloud, baseBranch: "feature/login")
        let cloud = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.recordedBodies["/v1/code/threads"])) as? [String: Any])
        XCTAssertEqual(cloud["baseBranch"] as? String, "feature/login")
    }

    /// A thread carries the member's title style, and the format only for a custom style; a thread made without a
    /// style sends neither, so the server's default applies.
    func testCreateCodeThreadSendsTheTitleStyle() async throws {
        StubURLProtocol.responses["/v1/code/threads"] = (
            201,
            #"{"thread":{"id":"cth-1","projectId":"p1","memberId":"aaron","title":"새 작업","model":"m","provider":"codex","executionTarget":"local","status":"idle","unreadCount":0,"titleStyle":"custom","titleFormat":"[팀키 번호] 핵심 설명","createdAt":"x","updatedAt":"y"}}"#
        )
        let transport = URLSessionMorphTransport(baseURL: URL(string: "https://stub.morph.test")!, token: "t", memberId: "aaron")

        _ = try await transport.createCodeThread(projectId: "p1", title: "새 작업", model: "m", executionTarget: .local, titleStyle: .custom, titleFormat: "[팀키 번호] 핵심 설명")
        let custom = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.recordedBodies["/v1/code/threads"])) as? [String: Any])
        XCTAssertEqual(custom["titleStyle"] as? String, "custom")
        XCTAssertEqual(custom["titleFormat"] as? String, "[팀키 번호] 핵심 설명")

        _ = try await transport.createCodeThread(projectId: "p1", title: "새 작업", model: "m", executionTarget: .local, titleStyle: .bracket, titleFormat: "[팀키 번호] 핵심 설명")
        let bracket = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.recordedBodies["/v1/code/threads"])) as? [String: Any])
        XCTAssertEqual(bracket["titleStyle"] as? String, "bracket")
        XCTAssertNil(bracket["titleFormat"])

        _ = try await transport.createCodeThread(projectId: "p1", title: "새 작업", model: "m", executionTarget: .local)
        let plain = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.recordedBodies["/v1/code/threads"])) as? [String: Any])
        XCTAssertNil(plain["titleStyle"])
        XCTAssertNil(plain["titleFormat"])
    }

    /// Swipe actions on a thread change one field each: archive, rename, and marking it unread again. The server
    /// answers with the updated thread.
    func testThreadSwipeActionsPatchOneFieldEach() async throws {
        StubURLProtocol.responses["/v1/code/threads/t1"] = (
            200,
            #"{"thread":{"id":"t1","projectId":"p1","memberId":"local","title":"Fix login","model":"claude/claude-sonnet-5-5","provider":"claude","executionTarget":"local","status":"idle","unreadCount":1,"archivedAt":"2026-11-29T01:00:00Z","createdAt":"2026-11-01T00:00:00Z","updatedAt":"2026-11-29T01:00:00Z"}}"#
        )
        let transport = URLSessionMorphTransport(baseURL: URL(string: "https://stub.morph.test")!, token: "t", memberId: "aaron")
        func sentBody() throws -> [String: Any] {
            let sent = try XCTUnwrap(StubURLProtocol.recordedBodies["/v1/code/threads/t1"])
            return try XCTUnwrap(JSONSerialization.jsonObject(with: sent) as? [String: Any])
        }

        let archived = try await transport.archiveCodeThread(threadId: "t1", archived: true)
        XCTAssertTrue(archived.isArchived)
        XCTAssertEqual(try sentBody() as NSDictionary, ["archived": true])

        _ = try await transport.renameCodeThread(threadId: "t1", title: "Fix login")
        XCTAssertEqual(try sentBody() as NSDictionary, ["title": "Fix login"])

        let unread = try await transport.markCodeThreadUnread(threadId: "t1")
        XCTAssertEqual(unread.unreadCount, 1)
        XCTAssertEqual(try sentBody() as NSDictionary, ["unreadCount": 1])
    }

    private static let threadJSON = #"{"id":"t1","projectId":"p1","memberId":"local","title":"Test","model":"m","provider":"claude","executionTarget":"local","status":"running","unreadCount":0,"queue":[{"id":"cq-1","prompt":"Next task","createdAt":"z"}],"createdAt":"x","updatedAt":"y"}"#

    /// A request sent while a turn runs goes to the follow-up mode's route, and the answer says what the server
    /// did with it.
    func testFollowUpGoesToSteerOrQueueAndReadsWhatTheServerDid() async throws {
        StubURLProtocol.responses["/v1/code/threads/t1/steer"] = (200, #"{"steered":true}"#)
        StubURLProtocol.responses["/v1/code/threads/t1/queue"] = (202, #"{"queued":true,"thread":"# + Self.threadJSON + "}")
        let transport = URLSessionMorphTransport(baseURL: URL(string: "https://stub.morph.test")!, token: "t", memberId: "aaron")

        let steered = try await transport.sendCodeFollowUp(
            threadId: "t1", mode: .steer, prompt: "pnpm으로 해 줘", images: nil,
            model: "claude/claude-sonnet-5-5", executionTarget: .cloud, accessMode: nil, reasoningEffort: nil
        )
        XCTAssertEqual(steered.steered, true)
        XCTAssertNil(steered.userMessage)
        let sent = try XCTUnwrap(StubURLProtocol.recordedBodies["/v1/code/threads/t1/steer"])
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: sent) as? [String: Any])
        XCTAssertEqual(payload["prompt"] as? String, "pnpm으로 해 줘")
        XCTAssertEqual(payload["model"] as? String, "claude/claude-sonnet-5-5")

        let queued = try await transport.sendCodeFollowUp(
            threadId: "t1", mode: .queue, prompt: "그다음 작업", images: nil,
            model: nil, executionTarget: nil, accessMode: nil, reasoningEffort: nil
        )
        XCTAssertEqual(queued.queued, true)
        XCTAssertEqual(queued.thread?.queue?.map(\.id), ["cq-1"])
    }

    func testQueueEditsRevertAndRewindUseTheirRoutes() async throws {
        StubURLProtocol.responses["/v1/code/threads/t1/queue/cq-1"] = (200, #"{"thread":"# + Self.threadJSON + "}")
        StubURLProtocol.responses["/v1/code/threads/t1/queue/reorder"] = (200, #"{"thread":"# + Self.threadJSON + "}")
        StubURLProtocol.responses["/v1/code/threads/t1/queue/cq-1/send"] = (
            202,
            #"{"thread":"# + Self.threadJSON + #","userMessage":{"id":"m5","threadId":"t1","role":"user","content":"그다음 작업","createdAt":"x"}}"#
        )
        StubURLProtocol.responses["/v1/code/threads/t1/revert"] = (
            200,
            #"{"message":{"id":"m3","threadId":"t1","role":"system","content":"파일 1개의 변경을 되돌렸습니다.","checkpointId":"ckp-2","revertOf":"m2","createdAt":"x"},"restored":["a.txt"],"conflicts":null,"skipped":null}"#
        )
        StubURLProtocol.responses["/v1/code/threads/t1/rewind"] = (
            202,
            #"{"thread":"# + Self.threadJSON + #","userMessage":{"id":"m6","threadId":"t1","role":"user","content":"다시 해 줘","createdAt":"x"},"restored":["a.txt"],"conflicts":null}"#
        )
        let transport = URLSessionMorphTransport(baseURL: URL(string: "https://stub.morph.test")!, token: "t", memberId: "aaron")

        let edited = try await transport.editCodeQueueItem(threadId: "t1", itemId: "cq-1", prompt: "고친 작업")
        XCTAssertEqual(edited.queue?.count, 1)
        let editBody = try XCTUnwrap(StubURLProtocol.recordedBodies["/v1/code/threads/t1/queue/cq-1"])
        XCTAssertEqual((try JSONSerialization.jsonObject(with: editBody) as? [String: Any])?["prompt"] as? String, "고친 작업")

        _ = try await transport.reorderCodeQueue(threadId: "t1", ids: ["cq-1"])
        let order = try XCTUnwrap(StubURLProtocol.recordedBodies["/v1/code/threads/t1/queue/reorder"])
        XCTAssertEqual((try JSONSerialization.jsonObject(with: order) as? [String: Any])?["ids"] as? [String], ["cq-1"])

        let sentNow = try await transport.sendCodeQueueItemNow(threadId: "t1", itemId: "cq-1")
        XCTAssertEqual(sentNow.userMessage?.content, "그다음 작업")

        let reverted = try await transport.revertCodeTurn(threadId: "t1", messageId: "m2")
        XCTAssertEqual(reverted.message.revertOf, "m2")
        XCTAssertEqual(reverted.restored, ["a.txt"])

        let rewound = try await transport.rewindCodeThread(
            threadId: "t1", messageId: "m1", prompt: "다시 해 줘", restoreFiles: true,
            model: nil, executionTarget: nil, accessMode: nil, reasoningEffort: nil
        )
        XCTAssertEqual(rewound.userMessage.content, "다시 해 줘")
        XCTAssertEqual(rewound.restored, ["a.txt"])
        let rewindBody = try XCTUnwrap(StubURLProtocol.recordedBodies["/v1/code/threads/t1/rewind"])
        let rewind = try XCTUnwrap(JSONSerialization.jsonObject(with: rewindBody) as? [String: Any])
        XCTAssertEqual(rewind["messageId"] as? String, "m1")
        XCTAssertEqual(rewind["restoreFiles"] as? Bool, true)
    }

    /// A thread deleted on another device answers its stream with 404 thread_not_found. The stream ends with one
    /// gone event, so the app stops following the thread instead of reconnecting to it for good.
    func testThreadStreamEndsWithGoneOnceTheThreadIsDeleted() async {
        StubURLProtocol.responses["/v1/code/threads/cth-deleted/stream"] = (404, #"{"error":"thread_not_found"}"#)
        let transport = URLSessionMorphTransport(baseURL: URL(string: "https://stub.morph.test")!, token: "t", memberId: "aaron")

        var events: [CodeStreamEvent] = []
        for await event in transport.streamCodeThread(threadId: "cth-deleted") {
            events.append(event)
        }

        XCTAssertEqual(events.map(\.type), ["gone"])
        XCTAssertEqual(events.first?.threadId, "cth-deleted")
    }

    /// Any other refusal says nothing about the thread: a Mac the relay cannot reach, or a 404 for another reason.
    /// The stream ends like a dropped connection, and the app tries again.
    func testThreadStreamEndsQuietlyOnOtherRefusals() async {
        StubURLProtocol.responses["/v1/code/threads/cth-1/stream"] = (503, #"{"error":"mac_offline"}"#)
        let transport = URLSessionMorphTransport(baseURL: URL(string: "https://stub.morph.test")!, token: "t", memberId: "aaron")

        var types: [String] = []
        for await event in transport.streamCodeThread(threadId: "cth-1") {
            types.append(event.type)
        }
        // An unknown path answers 404 not_found.
        for await event in transport.streamCodeThread(threadId: "cth-unknown") {
            types.append(event.type)
        }

        XCTAssertEqual(types, [])
    }

}

/// The calls for compaction, export, pages, pins, approval rules, full git, the workspace tree, skills, the harness and
/// project scripts reach their routes with their queries and bodies, and read the answers servers send.
final class URLSessionTransportParityTests: XCTestCase {
    private let threadJSON = #"{"id":"t1","projectId":"p1","memberId":"aaron","title":"작업","model":"m","provider":"codex","executionTarget":"local","status":"idle","unreadCount":0,"pinned":true,"createdAt":"x","updatedAt":"y"}"#
    private let gitJSON = #"{"isRepo":true,"workspace":"/w","branch":"feat","branches":["main","feat"],"files":[],"diff":"","worktrees":[]}"#
    private var transport: URLSessionMorphTransport!

    override func setUp() {
        super.setUp()
        URLProtocol.registerClass(StubURLProtocol.self)
        StubURLProtocol.responses = [:]
        StubURLProtocol.responseQueue = [:]
        StubURLProtocol.callCounts = [:]
        StubURLProtocol.recordedBodies = [:]
        StubURLProtocol.recordedHeaders = [:]
        StubURLProtocol.recordedMethods = [:]
        transport = URLSessionMorphTransport(baseURL: URL(string: "https://stub.morph.test")!, token: "t", memberId: "aaron")
    }

    override func tearDown() {
        URLProtocol.unregisterClass(StubURLProtocol.self)
        super.tearDown()
    }

    private func body(_ path: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.recordedBodies[path], path)) as? [String: Any], path)
    }

    private func requested(_ urlString: String) -> Bool {
        StubURLProtocol.recordedHeaders[urlString] != nil
    }

    func testThreadCompactionExportPagesPinsAndForks() async throws {
        StubURLProtocol.responses["/v1/code/threads/t1/compact"] = (200, #"{"ok":true,"summary":"요약","usage":{"inputTokens":1,"outputTokens":2,"contextTokens":3000,"contextWindow":200000}}"#)
        let compact = try await transport.compactCodeThread(threadId: "t1")
        XCTAssertTrue(compact.ok)
        XCTAssertEqual(compact.usage?.contextTokens, 3000)

        StubURLProtocol.responses["/v1/code/threads/t1/export"] = (200, ##"{"filename":"작업.md","markdown":"# 작업"}"##)
        let export = try await transport.exportCodeThread(threadId: "t1")
        XCTAssertEqual(export.filename, "작업.md")

        StubURLProtocol.responses["/v1/code/threads/t1/messages"] = (200, #"{"thread":\#(threadJSON),"messages":[],"artifacts":[],"hasMore":true,"totalCount":120}"#)
        let page = try await transport.fetchCodeMessagesPage(threadId: "t1", before: "m50", limit: 40)
        XCTAssertEqual(page.hasMore, true)
        XCTAssertTrue(requested("https://stub.morph.test/v1/code/threads/t1/messages?before=m50&limit=40"))
        _ = try await transport.fetchCodeMessagesPage(threadId: "t1", before: nil, limit: nil)
        XCTAssertTrue(requested("https://stub.morph.test/v1/code/threads/t1/messages"))

        StubURLProtocol.responses["/v1/code/threads/t1"] = (200, #"{"thread":\#(threadJSON)}"#)
        let pinned = try await transport.updateCodeThreadPinned(threadId: "t1", pinned: true)
        XCTAssertTrue(pinned.isPinned)
        XCTAssertEqual(try body("/v1/code/threads/t1")["pinned"] as? Bool, true)

        StubURLProtocol.responses["/v1/code/threads/t1/fork"] = (200, #"{"thread":\#(threadJSON),"messages":[],"nativeFork":true}"#)
        let fork = try await transport.forkCodeThread(threadId: "t1", upToMessageId: "m3", createWorktree: true, branch: "morph/fork", baseBranch: "main")
        XCTAssertEqual(fork.nativeFork, true)
        let forkBody = try body("/v1/code/threads/t1/fork")
        XCTAssertEqual(forkBody["messageId"] as? String, "m3")
        XCTAssertEqual(forkBody["upToMessageId"] as? String, "m3")
        XCTAssertEqual(forkBody["createWorktree"] as? Bool, true)
        XCTAssertEqual(forkBody["branch"] as? String, "morph/fork")
        XCTAssertEqual(forkBody["baseBranch"] as? String, "main")

        // The older fork call still sends only what it sent before.
        _ = try await transport.forkCodeThread(threadId: "t1", messageId: "m2")
        let older = try body("/v1/code/threads/t1/fork")
        XCTAssertEqual(older["messageId"] as? String, "m2")
        XCTAssertNil(older["createWorktree"])
    }

    func testApprovalDecisionsAndRules() async throws {
        let approvalJSON = #"{"approval":{"id":"a1","threadId":"t1","projectId":"p1","memberId":"aaron","target":"local","actionKind":"execute","title":"t","summary":"s","payload":"npm test","allowThreadAllowed":true,"allowPrefixAllowed":true,"status":"allow_prefix","decisionReason":"ok","createdAt":"x"}}"#
        StubURLProtocol.responses["/v1/code/approvals/a1/decide"] = (200, approvalJSON)
        let decided = try await transport.decideCodeApproval(id: "a1", decision: "allow_prefix", reason: "테스트는 항상", prefix: "npm test", scope: "project")
        XCTAssertEqual(decided.status, "allow_prefix")
        let full = try body("/v1/code/approvals/a1/decide")
        XCTAssertEqual(full["decision"] as? String, "allow_prefix")
        XCTAssertEqual(full["reason"] as? String, "테스트는 항상")
        XCTAssertEqual(full["prefix"] as? String, "npm test")
        XCTAssertEqual(full["scope"] as? String, "project")

        // The two-argument call keeps the body it always sent.
        _ = try await transport.decideCodeApproval(id: "a1", decision: "allow_once")
        XCTAssertEqual(try body("/v1/code/approvals/a1/decide").keys.sorted(), ["decision"])

        let rule = #"{"id":"r1","memberId":"aaron","projectId":"p1","prefix":"npm test","createdAt":"x"}"#
        StubURLProtocol.responses["/v1/code/approval-rules"] = (200, #"{"rules":[\#(rule)]}"#)
        let rules = try await transport.fetchCodeApprovalRules()
        XCTAssertEqual(rules.map(\.prefix), ["npm test"])
        // A server that answers with the bare list reads the same.
        StubURLProtocol.responses["/v1/code/approval-rules"] = (200, "[\(rule)]")
        let bare = try await transport.fetchCodeApprovalRules()
        XCTAssertEqual(bare.map(\.id), ["r1"])

        StubURLProtocol.responses["/v1/code/approval-rules"] = (201, #"{"rule":\#(rule)}"#)
        let created = try await transport.createCodeApprovalRule(projectId: "p1", actionKind: nil, prefix: "npm test")
        XCTAssertEqual(created.projectId, "p1")
        let createdBody = try body("/v1/code/approval-rules")
        XCTAssertEqual(createdBody["prefix"] as? String, "npm test")
        XCTAssertNil(createdBody["actionKind"])

        StubURLProtocol.responses["/v1/code/approval-rules/r1"] = (200, #"{"deleted":true}"#)
        try await transport.deleteCodeApprovalRule(id: "r1")
        XCTAssertTrue(requested("https://stub.morph.test/v1/code/approval-rules/r1"))

        StubURLProtocol.responses["/v1/code/approvals/a2/decide"] = (422, #"{"error":"sensitive_action_forbids_allow_prefix"}"#)
        do {
            _ = try await transport.decideCodeApproval(id: "a2", decision: "allow_prefix", reason: nil, prefix: "transfer", scope: nil)
            XCTFail("a sensitive action refuses a prefix rule")
        } catch SyncError.httpStatus(let status, let code) {
            XCTAssertEqual(status, 422)
            XCTAssertEqual(code, "sensitive_action_forbids_allow_prefix")
        }
    }

    func testGitRemoteStashDiffCommitAndPullRequests() async throws {
        let op = #"{"ok":true,"output":"done","git":\#(gitJSON)}"#
        for path in ["push", "pull", "fetch", "stash", "pr/create", "pr/merge", "worktree/remove", "worktree/apply"] {
            StubURLProtocol.responses["/v1/code/projects/p1/git/\(path)"] = (200, op)
        }

        let pushed = try await transport.gitPush(projectId: "p1", threadId: "t1", remote: "origin", branch: "feat", setUpstream: true, forceWithLease: false)
        XCTAssertEqual(pushed.output, "done")
        XCTAssertTrue(requested("https://stub.morph.test/v1/code/projects/p1/git/push?threadId=t1"))
        let push = try body("/v1/code/projects/p1/git/push")
        XCTAssertEqual(push["remote"] as? String, "origin")
        XCTAssertEqual(push["setUpstream"] as? Bool, true)
        XCTAssertEqual(push["forceWithLease"] as? Bool, false)

        _ = try await transport.gitPull(projectId: "p1", threadId: nil, rebase: true)
        XCTAssertEqual(try body("/v1/code/projects/p1/git/pull")["rebase"] as? Bool, true)
        XCTAssertTrue(requested("https://stub.morph.test/v1/code/projects/p1/git/pull"))

        _ = try await transport.gitFetch(projectId: "p1", threadId: "t1")
        XCTAssertTrue(requested("https://stub.morph.test/v1/code/projects/p1/git/fetch?threadId=t1"))

        _ = try await transport.gitStash(projectId: "p1", threadId: nil, action: "push", message: "wip", includeUntracked: true)
        let stash = try body("/v1/code/projects/p1/git/stash")
        XCTAssertEqual(stash["action"] as? String, "push")
        XCTAssertEqual(stash["message"] as? String, "wip")
        XCTAssertEqual(stash["includeUntracked"] as? Bool, true)

        StubURLProtocol.responses["/v1/code/projects/p1/git/branch-diff"] = (200, #"{"baseBranch":"main","headBranch":"feat","ahead":2,"behind":1,"files":[],"diff":"+x"}"#)
        let diff = try await transport.fetchCodeGitBranchDiff(projectId: "p1", threadId: "t1", base: "main")
        XCTAssertEqual(diff.ahead, 2)
        XCTAssertEqual(diff.diff, "+x")
        XCTAssertTrue(requested("https://stub.morph.test/v1/code/projects/p1/git/branch-diff?threadId=t1&base=main"))

        StubURLProtocol.responses["/v1/code/projects/p1/git/commit-message"] = (200, #"{"message":"feat(core): add search"}"#)
        let message = try await transport.generateCodeCommitMessage(projectId: "p1", threadId: nil, stagedOnly: true)
        XCTAssertEqual(message, "feat(core): add search")
        XCTAssertEqual(try body("/v1/code/projects/p1/git/commit-message")["stagedOnly"] as? Bool, true)

        StubURLProtocol.responses["/v1/code/projects/p1/git/commit"] = (200, #"{"ok":true,"commit":"abc123","git":\#(gitJSON)}"#)
        let amended = try await transport.commitCodeGit(projectId: "p1", threadId: "t1", message: "fix", amend: true)
        XCTAssertEqual(amended.commit, "abc123")
        XCTAssertEqual(try body("/v1/code/projects/p1/git/commit")["amend"] as? Bool, true)
        XCTAssertTrue(requested("https://stub.morph.test/v1/code/projects/p1/git/commit?threadId=t1"))
        _ = try await transport.commitCodeGit(projectId: "p1", threadId: nil, message: "plain")
        XCTAssertEqual(try body("/v1/code/projects/p1/git/commit").keys.sorted(), ["message"])

        StubURLProtocol.responses["/v1/code/projects/p1/git/pr"] = (200, #"{"available":true,"pr":{"number":7,"title":"Search","state":"OPEN","url":"https://github.com/o/r/pull/7","baseBranch":"main","headBranch":"feat","checks":[{"name":"ci","status":"completed","conclusion":"success"}]}}"#)
        let pr = try await transport.fetchCodeGitPR(projectId: "p1", threadId: "t1")
        XCTAssertEqual(pr.pr?.number, 7)
        XCTAssertEqual(pr.pr?.checks?.first?.conclusion, "success")

        _ = try await transport.createCodeGitPR(projectId: "p1", threadId: "t1", title: "Search", body: "본문", base: "main", draft: true)
        let create = try body("/v1/code/projects/p1/git/pr/create")
        XCTAssertEqual(create["title"] as? String, "Search")
        XCTAssertEqual(create["draft"] as? Bool, true)

        _ = try await transport.mergeCodeGitPR(projectId: "p1", threadId: "t1", number: 7, method: "squash", deleteBranch: true)
        let merge = try body("/v1/code/projects/p1/git/pr/merge")
        XCTAssertEqual(merge["number"] as? Int, 7)
        XCTAssertEqual(merge["method"] as? String, "squash")
    }

    func testWorktreesTreeSkillsHarnessScriptsAndHealth() async throws {
        StubURLProtocol.responses["/v1/code/projects/p1/git/worktree"] = (200, #"{"ok":true,"branch":"morph/x","worktreePath":"/w/.worktrees/x","setupOutput":"installed"}"#)
        let worktree = try await transport.createCodeWorktree(projectId: "p1", branch: "morph/x", baseBranch: "main", threadId: "t1", copyEnv: true, runSetup: true)
        XCTAssertEqual(worktree.setupOutput, "installed")
        let created = try body("/v1/code/projects/p1/git/worktree")
        XCTAssertEqual(created["threadId"] as? String, "t1")
        XCTAssertEqual(created["copyEnv"] as? Bool, true)
        XCTAssertEqual(created["runSetup"] as? Bool, true)

        StubURLProtocol.responses["/v1/code/projects/p1/git/worktree/remove"] = (200, #"{"ok":true}"#)
        _ = try await transport.removeCodeWorktree(projectId: "p1", worktreePath: "/w/.worktrees/x", branch: "morph/x", deleteBranch: true, force: false)
        XCTAssertEqual(try body("/v1/code/projects/p1/git/worktree/remove")["deleteBranch"] as? Bool, true)

        StubURLProtocol.responses["/v1/code/projects/p1/git/worktree/apply"] = (200, #"{"ok":true,"output":"merged"}"#)
        let applied = try await transport.applyCodeWorktree(projectId: "p1", threadId: "t1", worktreePath: "/w/.worktrees/x", targetBranch: "main", mode: "squash")
        XCTAssertEqual(applied.output, "merged")
        XCTAssertEqual(try body("/v1/code/projects/p1/git/worktree/apply")["mode"] as? String, "squash")

        StubURLProtocol.responses["/v1/code/projects/p1/tree"] = (200, #"{"root":"/w","path":"src","entries":[{"name":"a.swift","path":"src/a.swift","isDir":false,"ext":"swift"},{"name":"lib","path":"src/lib","isDir":true}]}"#)
        let tree = try await transport.fetchCodeWorkspaceTree(projectId: "p1", threadId: "t1", path: "src")
        XCTAssertEqual(tree.entries.map(\.isDir), [false, true])
        XCTAssertTrue(requested("https://stub.morph.test/v1/code/projects/p1/tree?threadId=t1&path=src"))

        let skill = ##"{"name":"review","description":"PR 검토","source":"global","path":"/s/review/SKILL.md","content":"# Review"}"##
        StubURLProtocol.responses["/v1/code/skills"] = (200, #"{"skills":[\#(skill)]}"#)
        let skills = try await transport.fetchCodeSkills(projectId: "p1")
        XCTAssertEqual(skills.map(\.id), ["global:review"])
        XCTAssertTrue(requested("https://stub.morph.test/v1/code/skills?projectId=p1"))
        StubURLProtocol.responses["/v1/code/skills/review"] = (200, #"{"skill":\#(skill)}"#)
        let saved = try await transport.saveCodeSkill(name: "review", description: "PR 검토", content: "# Review", projectId: nil)
        XCTAssertEqual(saved.content, "# Review")
        XCTAssertEqual(try body("/v1/code/skills/review")["content"] as? String, "# Review")
        try await transport.deleteCodeSkill(name: "review", projectId: "p1")
        XCTAssertTrue(requested("https://stub.morph.test/v1/code/skills/review?projectId=p1"))

        let config = ##"{"agentsMd":"# 규칙","agentsMdPath":"~/AGENTS.md","mcpServers":[{"name":"linear","transport":"http","url":"https://mcp.linear.app","enabled":true}]}"##
        StubURLProtocol.responses["/v1/code/harness/config"] = (200, #"{"config":\#(config)}"#)
        let harness = try await transport.fetchCodeHarnessConfig(projectId: nil)
        XCTAssertEqual(harness.mcpServers.map(\.name), ["linear"])
        StubURLProtocol.responses["/v1/code/harness/config"] = (200, config)
        let savedHarness = try await transport.saveCodeHarnessConfig(projectId: "p1", agentsMd: "# 규칙", projectAgentsMd: nil, mcpServers: nil)
        XCTAssertEqual(savedHarness.agentsMd, "# 규칙")
        let harnessBody = try body("/v1/code/harness/config")
        XCTAssertEqual(harnessBody["agentsMd"] as? String, "# 규칙")
        XCTAssertNil(harnessBody["mcpServers"], "a part left nil stays as it is on the server")

        let scripts = #"{"scripts":[{"id":"s1","name":"test","command":"npm test","kind":"test"}]}"#
        StubURLProtocol.responses["/v1/code/projects/p1/scripts"] = (200, scripts)
        let listed = try await transport.fetchCodeProjectScripts(projectId: "p1")
        XCTAssertEqual(listed.map(\.command), ["npm test"])
        _ = try await transport.saveCodeProjectScripts(projectId: "p1", scripts: listed)
        XCTAssertEqual((try body("/v1/code/projects/p1/scripts")["scripts"] as? [[String: Any]])?.first?["id"] as? String, "s1")
        StubURLProtocol.responses["/v1/code/projects/p1/scripts/s1/run"] = (200, #"{"block":{"id":"b1","kind":"terminal","command":"npm test"},"exitCode":0}"#)
        let run = try await transport.runCodeProjectScript(projectId: "p1", scriptId: "s1", threadId: "t1")
        XCTAssertEqual(run.exitCode, 0)
        XCTAssertEqual(try body("/v1/code/projects/p1/scripts/s1/run")["threadId"] as? String, "t1")

        StubURLProtocol.responses["/health"] = (200, #"{"status":"ok","version":"0.4.0","minAppVersion":"0.3.0","protocolVersion":2,"capabilities":["compact","fork_worktree"]}"#)
        let health = try await transport.fetchCodeDaemonHealth()
        XCTAssertEqual(health.version, "0.4.0")
        XCTAssertEqual(health.capabilities ?? [], ["compact", "fork_worktree"])
    }

    func testFileAttachmentsGoBesideImages() async throws {
        let sendJSON = #"{"thread":\#(threadJSON),"userMessage":{"id":"m1","threadId":"t1","role":"user","content":"x","createdAt":"x"}}"#
        StubURLProtocol.responses["/v1/code/threads/t1/messages"] = (200, sendJSON)
        let image = CodeImageAttachment(id: "i1", name: "shot.png", mimeType: "image/png", dataBase64: "AAAA")
        let pdf = CodeImageAttachment(id: "f1", name: "spec.pdf", mimeType: "application/pdf", sizeBytes: 1024, dataBase64: "JVBE")

        _ = try? await transport.sendCodeMessage(threadId: "t1", prompt: "봐 줘", images: [image, pdf], model: nil, executionTarget: nil)
        let mixed = try body("/v1/code/threads/t1/messages")
        XCTAssertEqual((mixed["images"] as? [[String: Any]])?.map { $0["name"] as? String }, ["shot.png"])
        XCTAssertEqual((mixed["attachments"] as? [[String: Any]])?.map { $0["name"] as? String }, ["spec.pdf"])

        _ = try? await transport.sendCodeMessage(threadId: "t1", prompt: "봐 줘", images: [image], model: nil, executionTarget: nil)
        let imagesOnly = try body("/v1/code/threads/t1/messages")
        XCTAssertEqual((imagesOnly["images"] as? [[String: Any]])?.count, 1)
        XCTAssertNil(imagesOnly["attachments"])

        _ = try? await transport.sendCodeFollowUp(threadId: "t1", mode: .steer, prompt: "이것도", images: [pdf], model: nil, executionTarget: nil, accessMode: nil, reasoningEffort: nil)
        let steer = try body("/v1/code/threads/t1/steer")
        XCTAssertNil(steer["images"])
        XCTAssertEqual((steer["attachments"] as? [[String: Any]])?.first?["mimeType"] as? String, "application/pdf")

        _ = try? await transport.sendCodeFollowUp(threadId: "t1", mode: .queue, prompt: "다음", images: [image, pdf], model: nil, executionTarget: nil, accessMode: nil, reasoningEffort: nil)
        let queue = try body("/v1/code/threads/t1/queue")
        XCTAssertEqual((queue["images"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual((queue["attachments"] as? [[String: Any]])?.count, 1)
    }

    func testFlexibleDecodingPrefersTheKeyThenTheValue() throws {
        struct Item: Decodable, Equatable { let id: String }
        XCTAssertEqual(try URLSessionMorphTransport.decodeFlexible([Item].self, from: Data(#"{"items":[{"id":"a"}],"total":1}"#.utf8), keys: ["items"]), [Item(id: "a")])
        XCTAssertEqual(try URLSessionMorphTransport.decodeFlexible([Item].self, from: Data(#"[{"id":"b"}]"#.utf8), keys: ["items"]), [Item(id: "b")])
        XCTAssertEqual(try URLSessionMorphTransport.decodeFlexible(String.self, from: Data(#"{"message":"hi"}"#.utf8), keys: ["message"]), "hi")
        XCTAssertThrowsError(try URLSessionMorphTransport.decodeFlexible(Item.self, from: Data(#"{"other":1}"#.utf8), keys: ["item"]))
    }

    func testCreateVoiceTranscriptionSessionPostsLanguagesAndKeywords() async throws {
        StubURLProtocol.responses["/v1/voice/transcription-session"] = (
            200,
            #"{"wsUrl":"wss://anymorph-resource.openai.azure.com/openai/v1/realtime?intent=transcription","clientSecret":"ek_stub","expiresAt":1796322338,"model":"gpt-live-transcribe","sampleRate":24000,"provider":"azure"}"#
        )
        let session = try await transport.createVoiceTranscriptionSession(
            VoiceTranscriptionSessionRequest(
                languages: ["ko", "en"],
                keywords: ["Morph", "SwiftUI"],
                prompt: "Developer dictation"
            )
        )
        XCTAssertEqual(session.clientSecret, "ek_stub")
        XCTAssertEqual(session.model, "gpt-live-transcribe")
        XCTAssertEqual(session.sampleRate, 24000)

        let raw = try XCTUnwrap(StubURLProtocol.recordedBodies["/v1/voice/transcription-session"])
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        XCTAssertEqual(sent["languages"] as? [String], ["ko", "en"])
        XCTAssertEqual(sent["keywords"] as? [String], ["Morph", "SwiftUI"])
        XCTAssertEqual(sent["prompt"] as? String, "Developer dictation")
    }

    /// Stale keep-alive socket drops (-1005) and brief Mac relay disconnects retry once for uploads and reads,
    /// while non-idempotent message sends fail immediately without duplicating prompts.
    func testTransientNetworkLossRetriesUploadsAndReadsOnceWithoutDuplicatingMessages() async throws {
        let uploadPath = "/v1/code/projects/p1/uploads"
        StubURLProtocol.responseQueue[uploadPath] = [
            .failure(URLError(.networkConnectionLost)),
            .success((201, #"{"upload":{"id":"u1","path":"/tmp/a.png","name":"a.png","mimeType":"image/png","sizeBytes":3,"url":"/v1/code/artifacts/u1/content"},"artifact":{"id":"u1","projectId":"p1","threadId":"t1","memberId":"aaron","name":"a.png","kind":"image","mimeType":"image/png","sizeBytes":3,"filePath":"/tmp/a.png","contentUrl":"/v1/code/artifacts/u1/content","createdAt":"2026-12-03T00:00:00Z"}}"#)),
        ]
        let uploaded = try await transport.uploadCodeFile(
            projectId: "p1",
            threadId: "t1",
            name: "a.png",
            mimeType: "image/png",
            dataBase64: Data("png".utf8).base64EncodedString()
        )
        XCTAssertEqual(uploaded.upload.id, "u1")
        XCTAssertEqual(StubURLProtocol.callCounts[uploadPath], 2)

        let messagesPath = "/v1/code/threads/t1/messages"
        StubURLProtocol.responseQueue[messagesPath] = [
            .success((502, #"{"error":"mac_disconnected"}"#)),
            .success((200, #"{"thread":{"id":"t1","projectId":"p1","memberId":"aaron","title":"테스트","model":"claude/claude-opus-5-5","provider":"claude","executionTarget":"local","status":"idle","unreadCount":0,"createdAt":"2026-12-03T00:00:00Z","updatedAt":"2026-12-03T00:00:00Z"},"messages":[],"artifacts":[],"hasMore":false,"totalCount":0}"#)),
        ]
        let page = try await transport.fetchCodeMessagesPage(threadId: "t1", before: nil, limit: 80)
        XCTAssertEqual(page.thread.id, "t1")
        XCTAssertEqual(StubURLProtocol.callCounts[messagesPath], 2)

        // Non-idempotent sendCodeMessage must NOT retry on network loss so it never creates duplicate turns.
        let sendPath = "/v1/code/threads/t2/messages"
        StubURLProtocol.responseQueue[sendPath] = [
            .failure(URLError(.networkConnectionLost)),
            .success((200, "{}")),
        ]
        do {
            _ = try await transport.sendCodeMessage(
                threadId: "t2",
                prompt: "hello",
                images: nil,
                model: "claude/claude-opus-5-5",
                executionTarget: .local,
                accessMode: .fullAccess,
                reasoningEffort: .high
            )
            XCTFail("expected sendCodeMessage to fail without retrying")
        } catch let err as URLError {
            XCTAssertEqual(err.code, .networkConnectionLost)
        }
        XCTAssertEqual(StubURLProtocol.callCounts[sendPath], 1)
    }

}
