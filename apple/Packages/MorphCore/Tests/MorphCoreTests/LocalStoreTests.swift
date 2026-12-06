import XCTest
@testable import MorphCore

final class LocalStoreTests: XCTestCase {
    func testCodeStatePersistsInNormalizedTablesAndIndexesThreadsAndMessagesInFTS5() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("morph-code-\(UUID().uuidString).sqlite3").path
        defer { try? FileManager.default.removeItem(atPath: path) }

        let proj = CodeProject(
            id: "proj-1",
            memberId: "local",
            name: "morph",
            workspacePath: "/Users/dev/project/morph",
            defaultTarget: .local,
            defaultModel: "claude/claude-sonnet-5-5",
            createdAt: "2026-12-01T00:00:00Z",
            updatedAt: "2026-12-01T00:00:00Z"
        )
        let thread = CodeThread(
            id: "cth-1",
            projectId: "proj-1",
            memberId: "local",
            title: "Process isolation refactor",
            model: "claude/claude-opus-5-5",
            provider: "claude",
            executionTarget: .local,
            branch: "refactor/os-isolation",
            status: "idle",
            unreadCount: 0,
            createdAt: "2026-12-01T00:01:00Z",
            updatedAt: "2026-12-01T00:02:00Z"
        )
        let snapshot = MorphCodeStateSnapshot(
            memberId: "local",
            projects: [proj],
            threads: [thread],
            approvals: [],
            artifacts: [],
            plugins: [],
            accounts: []
        )
        let messages = [
            CodeMessage(
                id: "cmsg-1",
                threadId: "cth-1",
                role: "user",
                content: "Apply process sandbox isolation for local runs",
                createdAt: "2026-12-01T00:01:10Z"
            ),
            CodeMessage(
                id: "cmsg-2",
                threadId: "cth-1",
                role: "assistant",
                content: "Configured SysProcAttr credential isolation successfully.",
                createdAt: "2026-12-01T00:01:50Z"
            ),
        ]

        do {
            let store = try LocalStore(path: path)
            try store.cacheCodeState(snapshot)
            try store.cacheCodeMessages(messages, threadId: "cth-1")
        }

        let reopened = try LocalStore(path: path)
        let restored = try XCTUnwrap(try reopened.cachedCodeState())
        XCTAssertEqual(restored.projects.map(\.id), ["proj-1"])
        XCTAssertEqual(restored.threads.map(\.id), ["cth-1"])
        XCTAssertEqual(try reopened.cachedCodeMessages(threadId: "cth-1").count, 2)

        let threadHits = try reopened.searchCode(query: "isolation")
        XCTAssertTrue(threadHits.contains(where: { $0.threadId == "cth-1" && $0.kind == "thread" }))

        let bodyHits = try reopened.searchCode(query: "SysProcAttr")
        XCTAssertTrue(bodyHits.contains(where: { $0.threadId == "cth-1" && $0.kind == "message" }))

        try reopened.forgetCodeMessages(threadId: "cth-1")
        XCTAssertTrue(try reopened.cachedCodeMessages(threadId: "cth-1").isEmpty)
        XCTAssertTrue(try reopened.searchCode(query: "SysProcAttr").isEmpty)
    }

    func testLocalStoreBurstWriteAndSearchPerformance() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("morph-perf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("perf.sqlite3").path
        let store = try LocalStore(path: path)

        let projects = (0..<10).map { i in
            CodeProject(
                id: "proj-\(i)",
                memberId: "local",
                name: "Project \(i)",
                workspacePath: "/workspace/proj-\(i)",
                defaultTarget: .local,
                defaultModel: "claude/claude-sonnet-5-5",
                createdAt: "2026-12-01T00:00:00Z",
                updatedAt: "2026-12-01T00:00:00Z"
            )
        }
        let threads = (0..<80).map { i in
            CodeThread(
                id: "cth-\(i)",
                projectId: "proj-\(i % 10)",
                memberId: "local",
                title: "Refactor subsystem \(i) performance optimization",
                model: "claude/claude-sonnet-5-5",
                provider: "claude",
                executionTarget: .local,
                accessMode: .defaultPermissions,
                reasoningEffort: .medium,
                branch: "perf/item-\(i)",
                status: "idle",
                createdAt: "2026-12-01T00:00:00Z",
                updatedAt: "2026-12-01T00:\(String(format: "%02d", i % 60)):00Z"
            )
        }
        let snapshot = MorphCodeStateSnapshot(
            memberId: "local",
            projects: projects,
            threads: threads,
            approvals: [],
            artifacts: [],
            plugins: [],
            accounts: []
        )
        let messages = (0..<40).map { i in
            CodeMessage(
                id: "cmsg-\(i)",
                threadId: "cth-0",
                role: i % 2 == 0 ? "user" : "assistant",
                content: "Message \(i): analyzing SQLite WAL throughput, FTS5 indexing latency, and SwiftUI frame budget.",
                createdAt: "2026-12-01T00:00:\(String(format: "%02d", i))Z"
            )
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<25 {
            store.cacheCodeStateAsync(snapshot)
            store.cacheCodeMessagesAsync(messages, threadId: "cth-0")
        }
        store.flushAsyncWrites()
        let writeMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        let t1 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<50 {
            let hits = try store.searchCode(query: "throughput", limit: 20)
            XCTAssertFalse(hits.isEmpty)
        }
        let searchMs = (CFAbsoluteTimeGetCurrent() - t1) * 1000.0

        XCTAssertEqual(try store.cachedCodeState()?.threads.count, 80)
        XCTAssertEqual(try store.cachedCodeMessages(threadId: "cth-0").count, 40)
        XCTAssertLessThan(writeMs, 1000.0)
        XCTAssertLessThan(searchMs, 1000.0)
    }

    func testFingerprintDeduplicationUpdatesOnChangeAndAfterForget() throws {
        let store = try LocalStore(path: ":memory:")
        let msg1 = CodeMessage(
            id: "m1",
            threadId: "t-fp",
            role: "user",
            content: "first version",
            createdAt: "2026-12-03T00:00:00Z"
        )
        try store.cacheCodeMessages([msg1], threadId: "t-fp")
        try store.cacheCodeMessages([msg1], threadId: "t-fp")
        XCTAssertEqual(try store.cachedCodeMessages(threadId: "t-fp").map(\.content), ["first version"])

        let msg2 = CodeMessage(
            id: "m1",
            threadId: "t-fp",
            role: "user",
            content: "second version",
            createdAt: "2026-12-03T00:00:01Z"
        )
        try store.cacheCodeMessages([msg2], threadId: "t-fp")
        XCTAssertEqual(try store.cachedCodeMessages(threadId: "t-fp").map(\.content), ["second version"])

        try store.forgetCodeMessages(threadId: "t-fp")
        XCTAssertTrue(try store.cachedCodeMessages(threadId: "t-fp").isEmpty)
        try store.cacheCodeMessages([msg2], threadId: "t-fp")
        XCTAssertEqual(try store.cachedCodeMessages(threadId: "t-fp").map(\.content), ["second version"])
    }
}
