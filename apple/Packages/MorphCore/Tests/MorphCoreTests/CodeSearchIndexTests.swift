import XCTest
@testable import MorphCore

final class CodeSearchIndexTests: XCTestCase {
    private func thread(_ id: String, project: String = "p1", title: String, branch: String? = nil) throws -> CodeThread {
        var json: [String: Any] = [
            "id": id, "projectId": project, "memberId": "local", "title": title, "model": "claude/claude-opus-5-5",
            "provider": "claude", "executionTarget": "local", "status": "idle", "unreadCount": 0,
            "createdAt": "2026-12-01T00:00:00Z", "updatedAt": "2026-12-01T00:00:00Z",
        ]
        if let branch { json["branch"] = branch }
        return try JSONDecoder().decode(CodeThread.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func message(_ id: String, thread: String, content: String, command: String? = nil) throws -> CodeMessage {
        var json: [String: Any] = ["id": id, "threadId": thread, "role": "assistant", "content": content, "createdAt": "2026-12-01T00:00:00Z"]
        if let command {
            json["blocks"] = [["id": "b-\(id)", "kind": "terminal", "title": "Terminal", "command": command]]
        }
        return try JSONDecoder().decode(CodeMessage.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func seededStore() throws -> LocalStore {
        let store = try LocalStore(path: ":memory:")
        try store.indexCodeThreads([
            thread("t1", title: "Docker worker deploy check", branch: "morph/deploy-check"),
            thread("t2", project: "p2", title: "Weekly report automation"),
        ])
        try store.indexCodeMessages(threadId: "t1", projectId: "p1", threadTitle: "Docker worker deploy check", messages: [
            message("m1", thread: "t1", content: "Call foo.bar() before the C++ build, then deploy."),
            message("m2", thread: "t1", content: "Done.", command: "npm run typecheck"),
        ])
        try store.indexCodeMessages(threadId: "t2", projectId: "p2", threadTitle: "Weekly report automation", messages: [
            message("m3", thread: "t2", content: "Uploaded weekly report to Linear."),
        ])
        return store
    }

    func testSearchFindsThreadsByTitleAndMessagesByTextAndCommands() throws {
        let store = try seededStore()

        let byTitle = try store.searchCode(query: "Dock")
        XCTAssertEqual(byTitle.map(\.id), ["t1"], "a title word finds the thread, not every message of it")
        XCTAssertEqual(byTitle.first?.kind, "thread")
        XCTAssertEqual(byTitle.first?.projectId, "p1")

        let byBranch = try store.searchCode(query: "deploy-check")
        XCTAssertEqual(byBranch.first?.id, "t1")

        let byText = try store.searchCode(query: "report Linear")
        XCTAssertEqual(byText.map(\.id), ["m3"])
        XCTAssertEqual(byText.first?.kind, "message")
        XCTAssertEqual(byText.first?.threadId, "t2")
        XCTAssertEqual(byText.first?.title, "Weekly report automation")
        XCTAssertTrue(byText.first?.snippet.contains("Linear") ?? false)

        let byCommand = try store.searchCode(query: "typecheck")
        XCTAssertEqual(byCommand.map(\.id), ["m2"])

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

        try store.indexCodeMessages(threadId: "t1", projectId: "p1", threadTitle: "Docker worker deploy check", messages: [
            message("m1", thread: "t1", content: "Rewritten answer about kubernetes."),
        ])
        XCTAssertTrue(try store.searchCode(query: "foo.bar").isEmpty)
        XCTAssertEqual(try store.searchCode(query: "kubernetes").map(\.id), ["m1"])

        try store.indexCodeThreads([thread("t1", title: "Cluster migration")])
        XCTAssertEqual(try store.searchCode(query: "Cluster").map(\.id), ["t1"])
        XCTAssertTrue(try store.searchCode(query: "Docker").isEmpty)
        XCTAssertEqual(try store.searchCode(query: "kubernetes").first?.title, "Cluster migration")

        try store.removeCodeThreadFromSearch(threadId: "t1")
        XCTAssertTrue(try store.searchCode(query: "kubernetes").isEmpty)
        XCTAssertTrue(try store.searchCode(query: "Cluster").isEmpty)
        XCTAssertEqual(try store.searchCode(query: "Linear").map(\.id), ["m3"])
    }

    func testSyncEngineIndexesFetchedConversations() async throws {
        let store = try LocalStore(path: ":memory:")
        let threadJSON = #"{"id":"t9","projectId":"p9","memberId":"local","title":"Search test","model":"m","provider":"codex","executionTarget":"local","status":"idle","unreadCount":0,"createdAt":"x","updatedAt":"y"}"#
        let response = try JSONDecoder().decode(
            CodeThreadMessagesResponse.self,
            from: Data(#"{"thread":\#(threadJSON),"messages":[{"id":"m9","threadId":"t9","role":"user","content":"find the flaky snapshot test","createdAt":"x"}],"artifacts":[]}"#.utf8)
        )
        let engine = SyncEngine(store: store, transport: MessagesOnlyTransport(response: response))
        _ = try await engine.fetchCodeMessages(threadId: "t9")
        XCTAssertEqual(try engine.searchCode(query: "flaky").map(\.id), ["m9"])
        XCTAssertEqual(try store.searchCode(query: "Search").map(\.id), ["t9"])
        try await engine.deleteCodeThread(id: "t9")
        XCTAssertTrue(try store.searchCode(query: "flaky").isEmpty)
    }
}

private struct MessagesOnlyTransport: MorphTransport {
    let response: CodeThreadMessagesResponse

    func fetchCodeMessages(threadId: String) async throws -> CodeThreadMessagesResponse { response }
    func deleteCodeThread(id: String) async throws {}
}
