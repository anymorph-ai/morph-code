import XCTest
@testable import MorphCore

final class CodeSearchIndexTests: XCTestCase {
    private func thread(_ id: String, project: String = "p1", title: String, branch: String? = nil) throws -> CodeThread {
        var json: [String: Any] = [
            "id": id, "projectId": project, "memberId": "aaron", "title": title, "model": "claude/claude-opus-5-5",
            "provider": "claude", "executionTarget": "local", "status": "idle", "unreadCount": 0,
            "createdAt": "2026-12-01T00:00:00Z", "updatedAt": "2026-12-01T00:00:00Z",
        ]
        if let branch { json["branch"] = branch }
        return try JSONDecoder().decode(CodeThread.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func message(_ id: String, thread: String, content: String, command: String? = nil) throws -> CodeMessage {
        var json: [String: Any] = ["id": id, "threadId": thread, "role": "assistant", "content": content, "createdAt": "2026-12-01T00:00:00Z"]
        if let command {
            json["blocks"] = [["id": "b-\(id)", "kind": "terminal", "title": "터미널", "command": command]]
        }
        return try JSONDecoder().decode(CodeMessage.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func seededStore() throws -> LocalStore {
        let store = try LocalStore(path: ":memory:")
        try store.indexCodeThreads([
            thread("t1", title: "Hetzner 워커 배포 점검", branch: "morph/deploy-check"),
            thread("t2", project: "p2", title: "GEO 리포트 자동화"),
        ])
        try store.indexCodeMessages(threadId: "t1", projectId: "p1", threadTitle: "Hetzner 워커 배포 점검", messages: [
            message("m1", thread: "t1", content: "Call foo.bar() before the C++ build, then deploy."),
            message("m2", thread: "t1", content: "Done.", command: "npm run typecheck"),
        ])
        try store.indexCodeMessages(threadId: "t2", projectId: "p2", threadTitle: "GEO 리포트 자동화", messages: [
            message("m3", thread: "t2", content: "주간 리포트를 Linear에 올렸습니다."),
        ])
        return store
    }

    func testSearchFindsThreadsByTitleAndMessagesByTextAndCommands() throws {
        let store = try seededStore()

        let byTitle = try store.searchCode(query: "Hetz")
        XCTAssertEqual(byTitle.map(\.id), ["t1"], "a title word finds the thread, not every message of it")
        XCTAssertEqual(byTitle.first?.kind, "thread")
        XCTAssertEqual(byTitle.first?.projectId, "p1")

        let byBranch = try store.searchCode(query: "deploy-check")
        XCTAssertEqual(byBranch.first?.id, "t1")

        let byText = try store.searchCode(query: "리포트 Linear")
        XCTAssertEqual(byText.map(\.id), ["m3"])
        XCTAssertEqual(byText.first?.kind, "message")
        XCTAssertEqual(byText.first?.threadId, "t2")
        XCTAssertEqual(byText.first?.title, "GEO 리포트 자동화")
        XCTAssertTrue(byText.first?.snippet.contains("Linear") ?? false)

        let byCommand = try store.searchCode(query: "typecheck")
        XCTAssertEqual(byCommand.map(\.id), ["m2"])

        // Every word must match, as a prefix.
        XCTAssertEqual(try store.searchCode(query: "dep"), try store.searchCode(query: "deplo"))
        XCTAssertTrue(try store.searchCode(query: "deploy nonexistentword").isEmpty)
        XCTAssertEqual(try store.searchCode(query: "d", limit: 1).count, 1)
    }

    func testPunctuationNeverBreaksTheQuery() throws {
        let store = try seededStore()
        XCTAssertEqual(try store.searchCode(query: "foo.bar").map(\.id), ["m1"])
        XCTAssertEqual(try store.searchCode(query: "foo.bar()").map(\.id), ["m1"])
        XCTAssertTrue(try store.searchCode(query: "C++").contains { $0.id == "m1" })
        for query in ["\"", "\"\"\"", "*", "(", ")", "AND", "OR NOT", "NEAR(", "a:b", "-", "+", "^", "{x}", "' OR 1=1 --", "foo\"bar", "", "   "] {
            XCTAssertNoThrow(try store.searchCode(query: query), query)
        }
        XCTAssertTrue(try store.searchCode(query: "\"").isEmpty)
        XCTAssertTrue(try store.searchCode(query: "++ --").isEmpty)
        XCTAssertEqual(LocalStore.ftsPrefixQuery("foo\"bar baz", column: "body"), #"body : "foo""bar"* AND body : "baz"*"#)
        XCTAssertNil(LocalStore.ftsPrefixQuery("  -- ** "))
    }

    func testRenameReindexAndRemove() throws {
        let store = try seededStore()

        // Indexing a message again replaces it.
        try store.indexCodeMessages(threadId: "t1", projectId: "p1", threadTitle: "Hetzner 워커 배포 점검", messages: [
            message("m1", thread: "t1", content: "Rewritten answer about kubernetes."),
        ])
        XCTAssertTrue(try store.searchCode(query: "foo.bar").isEmpty)
        XCTAssertEqual(try store.searchCode(query: "kubernetes").map(\.id), ["m1"])

        // A renamed thread's messages show the new title.
        try store.indexCodeThreads([thread("t1", title: "Ryzen 서버 이전")])
        XCTAssertEqual(try store.searchCode(query: "Ryzen").map(\.id), ["t1"])
        XCTAssertTrue(try store.searchCode(query: "Hetzner").isEmpty)
        XCTAssertEqual(try store.searchCode(query: "kubernetes").first?.title, "Ryzen 서버 이전")

        try store.removeCodeThreadFromSearch(threadId: "t1")
        XCTAssertTrue(try store.searchCode(query: "kubernetes").isEmpty)
        XCTAssertTrue(try store.searchCode(query: "Ryzen").isEmpty)
        XCTAssertEqual(try store.searchCode(query: "Linear").map(\.id), ["m3"])
    }

    func testSyncEngineIndexesFetchedConversations() async throws {
        let store = try LocalStore(path: ":memory:")
        let threadJSON = #"{"id":"t9","projectId":"p9","memberId":"aaron","title":"검색 테스트","model":"m","provider":"codex","executionTarget":"local","status":"idle","unreadCount":0,"createdAt":"x","updatedAt":"y"}"#
        let response = try JSONDecoder().decode(
            CodeThreadMessagesResponse.self,
            from: Data(#"{"thread":\#(threadJSON),"messages":[{"id":"m9","threadId":"t9","role":"user","content":"find the flaky snapshot test","createdAt":"x"}],"artifacts":[]}"#.utf8)
        )
        let engine = SyncEngine(store: store, transport: MessagesOnlyTransport(response: response))
        _ = try await engine.fetchCodeMessages(threadId: "t9")
        XCTAssertEqual(try engine.searchCode(query: "flaky").map(\.id), ["m9"])
        XCTAssertEqual(try store.searchCode(query: "검색").map(\.id), ["t9"])
        try await engine.deleteCodeThread(id: "t9")
        XCTAssertTrue(try store.searchCode(query: "flaky").isEmpty)
    }
}

/// A transport that only answers a thread's messages and deletes; the rest of the protocol fails.
private struct MessagesOnlyTransport: MorphTransport {
    let response: CodeThreadMessagesResponse

    func fetchCodeMessages(threadId: String) async throws -> CodeThreadMessagesResponse { response }
    func deleteCodeThread(id: String) async throws {}
}
