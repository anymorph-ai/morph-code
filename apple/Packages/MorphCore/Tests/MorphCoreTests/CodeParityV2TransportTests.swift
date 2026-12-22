import XCTest
@testable import MorphCore

/// Serves canned answers for the parity v2 calls and records each request's full URL, method and body.
private final class ParityStubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var responses: [String: (status: Int, body: String)] = [:]
    nonisolated(unsafe) static var requests: [(method: String, url: URL, body: Data?)] = []

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "parity.morph.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        var body = request.httpBody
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
            body = data
        }
        Self.requests.append((request.httpMethod ?? "GET", request.url!, body))
        let canned = Self.responses[request.url?.path ?? ""] ?? (404, #"{"error":"not_found"}"#)
        let response = HTTPURLResponse(url: request.url!, statusCode: canned.status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(canned.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// PR details, CI logs, review replies, commit history, AI review, CLI sessions and plan approvals reach their
/// routes with their queries and bodies, on the cloud or the member's Mac.
final class CodeParityV2TransportTests: XCTestCase {
    private let prJSON = #"{"number":12,"title":"Fix login","state":"OPEN","url":"https://github.com/o/r/pull/12","baseBranch":"main","headBranch":"fix/login","checks":[{"name":"build","status":"COMPLETED","conclusion":"FAILURE","runId":991}]}"#
    private let commitJSON = #"{"sha":"abc123def","shortSha":"abc123d","subject":"fix: login","author":"Aaron","date":"2026-12-01T10:00:00Z","relativeDate":"2 hours ago","filesChanged":1,"additions":3,"deletions":1}"#
    private let projectJSON = #"{"id":"p1","memberId":"aaron","name":"app","workspacePath":"/w/app","defaultTarget":"local","defaultModel":"codex/gpt","createdAt":"x","updatedAt":"y"}"#
    private let threadJSON = #"{"id":"t1","projectId":"p1","memberId":"aaron","title":"가져온 세션","model":"m","provider":"codex","executionTarget":"local","status":"idle","unreadCount":0,"createdAt":"x","updatedAt":"y"}"#
    private let approvalJSON = #"{"approval":{"id":"a1","threadId":"t1","projectId":"p1","memberId":"aaron","target":"local","actionKind":"plan_approval","title":"t","summary":"s","payload":"plan","allowThreadAllowed":false,"status":"allow_once","targetAccessMode":"full_access","clearContext":true,"createdAt":"x"}}"#
    private var transport: URLSessionMorphTransport!

    override func setUp() {
        super.setUp()
        URLProtocol.registerClass(ParityStubURLProtocol.self)
        ParityStubURLProtocol.responses = [:]
        ParityStubURLProtocol.requests = []
        transport = URLSessionMorphTransport(baseURL: URL(string: "https://parity.morph.test")!, token: "t", memberId: "aaron")
    }

    override func tearDown() {
        URLProtocol.unregisterClass(ParityStubURLProtocol.self)
        super.tearDown()
    }

    private var last: (method: String, url: URL, body: Data?) {
        get throws { try XCTUnwrap(ParityStubURLProtocol.requests.last) }
    }

    private func query(_ url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    private func jsonBody() throws -> [String: Any] {
        let data = try XCTUnwrap(last.body)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testPRDetailsAndCILogsReadTheirQueriesAndAnswers() async throws {
        let details = #"{"pr":\#(prJSON),"body":"본문","reviewThreads":[{"id":"RT_1","path":"src/a.ts","line":4,"isResolved":false,"comments":[{"id":"c1","author":"bot","body":"null check","createdAt":"x"}]}],"issueComments":[]}"#
        ParityStubURLProtocol.responses["/v1/code/projects/p1/git/pr/details"] = (200, #"{"details":\#(details)}"#)
        let wrapped = try await transport.fetchCodeGitPRDetails(projectId: "p1", threadId: "t1", number: 12)
        XCTAssertEqual(wrapped.pr.checks?.first?.runId, 991)
        XCTAssertEqual(wrapped.reviewThreads.first?.comments.first?.body, "null check")
        XCTAssertEqual(try last.method, "GET")
        XCTAssertEqual(query(try last.url), ["threadId": "t1", "number": "12"])

        ParityStubURLProtocol.responses["/v1/code/projects/p1/git/pr/details"] = (200, details)
        let bare = try await transport.fetchCodeGitPRDetails(projectId: "p1", threadId: nil, number: nil)
        XCTAssertEqual(bare, wrapped)
        XCTAssertEqual(query(try last.url), [:])

        ParityStubURLProtocol.responses["/v1/code/projects/p1/git/pr/ci-logs"] = (200, #"{"ok":true,"check":"build","runId":991,"log":"error TS2322","truncated":true}"#)
        let logs = try await transport.fetchCodeGitPRCILogs(projectId: "p1", threadId: nil, number: 12, check: "build", tailLines: 200)
        XCTAssertEqual(logs.log, "error TS2322")
        XCTAssertEqual(logs.truncated, true)
        XCTAssertEqual(query(try last.url), ["number": "12", "check": "build", "tailLines": "200"])
    }

    func testReplyToAReviewThreadPostsTheReplyAndResolve() async throws {
        ParityStubURLProtocol.responses["/v1/code/projects/p1/git/pr/reply"] = (200, #"{"ok":true,"output":"replied"}"#)
        let res = try await transport.replyCodeGitPR(projectId: "p1", threadId: "t1", number: 12, reviewThreadId: "RT_1", body: "고쳤습니다", resolve: true)
        XCTAssertEqual(res.output, "replied")
        XCTAssertEqual(try last.method, "POST")
        XCTAssertEqual(query(try last.url), ["threadId": "t1"])
        let body = try jsonBody()
        XCTAssertEqual(body["number"] as? Int, 12)
        XCTAssertEqual(body["reviewThreadId"] as? String, "RT_1")
        XCTAssertEqual(body["body"] as? String, "고쳤습니다")
        XCTAssertEqual(body["resolve"] as? Bool, true)

        // A comment on the PR itself has no review thread.
        _ = try await transport.replyCodeGitPR(projectId: "p1", threadId: nil, number: nil, reviewThreadId: nil, body: "LGTM", resolve: false)
        XCTAssertEqual(try jsonBody().keys.sorted(), ["body", "resolve"])
    }

    func testCommitLogAndCommitDiff() async throws {
        ParityStubURLProtocol.responses["/v1/code/projects/p1/git/log"] = (200, #"{"commits":[\#(commitJSON)]}"#)
        let log = try await transport.fetchCodeGitLog(projectId: "p1", threadId: "t1", limit: 40)
        XCTAssertEqual(log.map(\.shortSha), ["abc123d"])
        XCTAssertEqual(query(try last.url), ["threadId": "t1", "limit": "40"])

        ParityStubURLProtocol.responses["/v1/code/projects/p1/git/log"] = (200, "[\(commitJSON)]")
        let bare = try await transport.fetchCodeGitLog(projectId: "p1", threadId: nil, limit: 5)
        XCTAssertEqual(bare.first?.id, "abc123def")

        let diff = #"{"commit":\#(commitJSON),"files":[{"path":"src/a.ts","status":"M","additions":3,"deletions":1}],"diff":"@@ -1 +1 @@"}"#
        ParityStubURLProtocol.responses["/v1/code/projects/p1/git/commit-diff"] = (200, diff)
        let commitDiff = try await transport.fetchCodeGitCommitDiff(projectId: "p1", threadId: nil, sha: "abc123def")
        XCTAssertEqual(commitDiff.files.map(\.path), ["src/a.ts"])
        XCTAssertEqual(commitDiff.diff, "@@ -1 +1 @@")
        XCTAssertEqual(query(try last.url), ["sha": "abc123def"])

        ParityStubURLProtocol.responses["/v1/code/projects/p1/git/commit-diff"] = (200, #"{"commitDiff":\#(diff)}"#)
        let wrapped = try await transport.fetchCodeGitCommitDiff(projectId: "p1", threadId: nil, sha: "abc123def")
        XCTAssertEqual(wrapped, commitDiff)
    }

    func testAIReviewPostsItsScope() async throws {
        let review = #"{"ok":true,"scope":"branch","summary":"1 issue","findings":[{"id":"f1","severity":"high","file":"src/a.ts","line":4,"title":"Null","detail":"user may be nil"}],"model":"claude"}"#
        ParityStubURLProtocol.responses["/v1/code/projects/p1/git/review"] = (200, review)
        let res = try await transport.runCodeGitReview(projectId: "p1", threadId: "t1", scope: "branch", baseBranch: "main")
        XCTAssertEqual(res.findings.map(\.severity), ["high"])
        XCTAssertEqual(try last.method, "POST")
        XCTAssertEqual(query(try last.url), ["threadId": "t1"])
        XCTAssertEqual(try jsonBody()["scope"] as? String, "branch")
        XCTAssertEqual(try jsonBody()["baseBranch"] as? String, "main")

        ParityStubURLProtocol.responses["/v1/code/projects/p1/git/review"] = (200, #"{"review":\#(review)}"#)
        _ = try await transport.runCodeGitReview(projectId: "p1", threadId: nil, scope: "working", baseBranch: "  ")
        XCTAssertEqual(try jsonBody().keys.sorted(), ["scope"])
    }

    func testCLISessionsListImportAndHandoff() async throws {
        let session = #"{"id":"s-1","provider":"codex","cwd":"/w/app","projectName":"app","title":"로그인 고치기","updatedAt":"x","messageCount":8,"sourcePath":"/Users/a/.codex/sessions/s-1.jsonl"}"#
        ParityStubURLProtocol.responses["/v1/code/cli-sessions"] = (200, #"{"sessions":[\#(session)]}"#)
        let sessions = try await transport.fetchCodeCLISessions(provider: "codex", limit: 20)
        XCTAssertEqual(sessions.map(\.title), ["로그인 고치기"])
        XCTAssertEqual(query(try last.url), ["provider": "codex", "limit": "20"])

        let imported = #"{"project":\#(projectJSON),"thread":\#(threadJSON),"messages":[{"id":"m1","threadId":"t1","role":"user","content":"로그인 고쳐 줘","createdAt":"x"}]}"#
        ParityStubURLProtocol.responses["/v1/code/cli-sessions/import"] = (200, imported)
        let res = try await transport.importCodeCLISession(provider: "codex", sessionId: "s-1", cwd: "/w/app", sourcePath: nil)
        XCTAssertEqual(res.project.id, "p1")
        XCTAssertEqual(res.thread.title, "가져온 세션")
        XCTAssertEqual(res.messages.map(\.content), ["로그인 고쳐 줘"])
        XCTAssertEqual(try last.method, "POST")
        XCTAssertEqual(try jsonBody().keys.sorted(), ["cwd", "provider", "sessionId"])

        ParityStubURLProtocol.responses["/v1/code/threads/t1/cli-handoff"] = (200, #"{"handoff":{"provider":"codex","sessionId":"s-1","cwd":"/w/app","command":"codex resume s-1","available":true}}"#)
        let handoff = try await transport.fetchCodeCLIHandoff(threadId: "t1")
        XCTAssertEqual(handoff.command, "codex resume s-1")
        XCTAssertTrue(handoff.available)
    }

    func testSideChatOpensHiddenAndContinuesAsThread() async throws {
        let sideJSON = #"{"id":"t2","projectId":"p1","memberId":"aaron","parentThreadId":"t1","kind":"side","title":"Side Chat","model":"m","provider":"codex","executionTarget":"local","accessMode":"plan","status":"idle","unreadCount":0,"createdAt":"x","updatedAt":"y"}"#
        ParityStubURLProtocol.responses["/v1/code/threads/t1/side"] = (201, #"{"thread":\#(sideJSON)}"#)
        let side = try await transport.createCodeSideChat(threadId: "t1", model: nil, effort: .high)
        XCTAssertTrue(side.isSideChat)
        XCTAssertEqual(side.parentThreadId, "t1")
        XCTAssertEqual(try last.method, "POST")
        XCTAssertEqual(try jsonBody().keys.sorted(), ["reasoningEffort"])
        XCTAssertEqual(try jsonBody()["reasoningEffort"] as? String, "high")

        let promoted = #"{"id":"t2","projectId":"p1","memberId":"aaron","parentThreadId":"t1","title":"Why? (Side Chat)","model":"m","provider":"codex","executionTarget":"local","status":"idle","unreadCount":0,"createdAt":"x","updatedAt":"y"}"#
        ParityStubURLProtocol.responses["/v1/code/threads/t2/promote"] = (200, #"{"thread":\#(promoted),"messages":[{"id":"m1","threadId":"t2","role":"user","content":"Why?","createdAt":"x"}]}"#)
        let res = try await transport.promoteCodeSideChat(threadId: "t2")
        XCTAssertFalse(res.thread.isSideChat)
        XCTAssertEqual(res.messages.map(\.content), ["Why?"])
        XCTAssertEqual(try last.url.path, "/v1/code/threads/t2/promote")
    }

    func testPlanApprovalCarriesTheAccessModeAndClearContext() async throws {
        ParityStubURLProtocol.responses["/v1/code/approvals/a1/decide"] = (200, approvalJSON)
        let decided = try await transport.decideCodeApproval(
            id: "a1", decision: "allow_once", reason: nil, prefix: nil, scope: nil, targetAccessMode: .fullAccess, clearContext: true
        )
        XCTAssertEqual(decided.targetAccessMode, .fullAccess)
        let body = try jsonBody()
        XCTAssertEqual(body["targetAccessMode"] as? String, "full_access")
        XCTAssertEqual(body["clearContext"] as? Bool, true)

        // The older calls keep the body they always sent.
        _ = try await transport.decideCodeApproval(id: "a1", decision: "allow_once")
        XCTAssertEqual(try jsonBody().keys.sorted(), ["decision"])
        _ = try await transport.decideCodeApproval(id: "a1", decision: "denied", reason: "아니요", prefix: nil, scope: nil)
        XCTAssertEqual(try jsonBody().keys.sorted(), ["decision", "reason"])
    }

    func testTheEngineRoutesLocalWorkToRegisteredLocalDaemon() async throws {
        let engine = SyncEngine(store: try LocalStore(path: ":memory:"), transport: transport)
        ParityStubURLProtocol.responses["/v1/code/threads/t1/cli-handoff"] = (200, #"{"provider":"claude","available":true}"#)
        let handoff = try await engine.fetchCodeCLIHandoff(threadId: "t1", target: .local)
        XCTAssertTrue(handoff.available)
        XCTAssertEqual(try last.url.path, "/v1/code/threads/t1/cli-handoff")

        let bridge = URLSessionMorphTransport(baseURL: URL(string: "https://parity.morph.test/bridge")!, token: "b", memberId: "local")
        await engine.setLocalCodeTransport(bridge)
        ParityStubURLProtocol.responses["/bridge/v1/code/cli-sessions"] = (200, "[]")
        let local = try await engine.fetchCodeCLISessions(target: .local)
        XCTAssertEqual(local, [])
        XCTAssertEqual(try last.url.path, "/bridge/v1/code/cli-sessions")
        XCTAssertEqual(query(try last.url), ["provider": "all", "limit": "40"])

        ParityStubURLProtocol.responses["/bridge/v1/code/approvals/a1/decide"] = (200, approvalJSON)
        let decided = try await engine.decideCodeApproval(id: "a1", decision: "allow_once", reason: nil, targetAccessMode: .plan, clearContext: false, target: .local)
        XCTAssertEqual(decided.clearContext, true)
        XCTAssertEqual(try last.url.path, "/bridge/v1/code/approvals/a1/decide")
        XCTAssertEqual(try jsonBody()["targetAccessMode"] as? String, "plan")
        XCTAssertEqual(try jsonBody()["clearContext"] as? Bool, false)
    }
}

/// A transport with no relay and none of the parity v2 calls.
private actor PlainTransport: MorphTransport {
    private(set) var decisions: [String] = []

    func decideCodeApproval(id: String, decision: String) async throws -> CodeApproval {
        decisions.append(decision)
        return CodeApproval(
            id: id, threadId: "t1", projectId: "p1", memberId: "local", target: .local, actionKind: "execute",
            title: "t", summary: "s", payload: "p", allowThreadAllowed: true, status: decision, createdAt: "x"
        )
    }
}

final class CodeParityV2DefaultsTests: XCTestCase {
    private func status(_ error: Error) -> (Int, String?)? {
        if case let SyncError.httpStatus(code, reason) = error { return (code, reason) }
        return nil
    }

    func testOlderTransportsFailTheNewCallsClearlyAndKeepPlainDecisions() async throws {
        let transport = PlainTransport()
        let engine = SyncEngine(store: try LocalStore(path: ":memory:"), transport: transport)

        let plain = try await engine.decideCodeApproval(id: "a1", decision: "allow_once", reason: nil, target: .cloud)
        XCTAssertEqual(plain.status, "allow_once")
        let decisions = await transport.decisions
        XCTAssertEqual(decisions, ["allow_once"])

        let unsupportedCalls: [@Sendable () async throws -> Void] = [
            { _ = try await engine.decideCodeApproval(id: "a1", decision: "allow_once", reason: nil, targetAccessMode: .fullAccess, target: .cloud) },
            { _ = try await engine.decideCodeApproval(id: "a1", decision: "allow_once", reason: nil, clearContext: true, target: .cloud) },
            { _ = try await engine.fetchCodeGitPRDetails(projectId: "p1", target: .cloud) },
            { _ = try await engine.fetchCodeGitPRCILogs(projectId: "p1", target: .cloud) },
            { _ = try await engine.replyCodeGitPR(projectId: "p1", body: "x", target: .cloud) },
            { _ = try await engine.fetchCodeGitLog(projectId: "p1", target: .cloud) },
            { _ = try await engine.fetchCodeGitCommitDiff(projectId: "p1", sha: "abc", target: .cloud) },
            { _ = try await engine.runCodeGitReview(projectId: "p1", target: .cloud) },
            { _ = try await engine.fetchCodeCLISessions(target: .cloud) },
            { _ = try await engine.importCodeCLISession(provider: "codex", sessionId: "s", cwd: "/w", target: .cloud) },
            { _ = try await engine.fetchCodeCLIHandoff(threadId: "t1", target: .cloud) },
        ]
        for call in unsupportedCalls {
            do {
                try await call()
                XCTFail("the call needs a transport that knows it")
            } catch {
                XCTAssertEqual(status(error)?.0, 501)
                XCTAssertEqual(status(error)?.1, "unsupported")
            }
        }
    }
}
