import Foundation
import XCTest
@testable import MorphCore

final class MorphCodeTests: XCTestCase {
    override func invokeTest() {
        MorphLocalization.withLanguage(.en) { super.invokeTest() }
    }

    func testLocalStoreCachesMorphCodeStateAndMessages() throws {
        let store = try LocalStore(path: ":memory:")
        let now = "2026-11-27T14:00:00Z"
        let snapshot = MorphCodeStateSnapshot(
            memberId: "local",
            memberOsUser: "dev",
            hostRuntime: "local-mac",
            projects: [
                CodeProject(id: "p1", memberId: "local", name: "morph", workspacePath: "/Users/dev/project/morph", createdAt: now, updatedAt: now)
            ],
            threads: [
                CodeThread(id: "t1", projectId: "p1", memberId: "local", title: "Local check", model: "claude/claude-sonnet-5-5", provider: "claude", executionTarget: .local, status: "idle", createdAt: now, updatedAt: now)
            ],
            approvals: [],
            artifacts: [],
            plugins: [
                CodePluginConnection(provider: "github", label: "GitHub", connected: true, accountLabel: "example-org", scopes: ["repo"], mcpInjected: true, updatedAt: now)
            ],
            accounts: [
                CodeAccountView(id: "claude-1", provider: "claude", email: "dev@example.com", plan: "max", quota5hPct: 12, quota7dPct: 20, estimatedTokens: 500_000, isOwnerSeat: true, paused: false, healthy: true)
            ]
        )

        try store.cacheCodeState(snapshot)
        let loaded = try store.cachedCodeState()
        XCTAssertEqual(loaded, snapshot)

        let msg = CodeMessage(
            id: "m1",
            threadId: "t1",
            role: "assistant",
            content: "Tests passed",
            blocks: [CodeTurnBlock(id: "b1", kind: "terminal", title: "go test", command: "go test ./...", stdout: "PASS", exitCode: 0)],
            model: "claude/claude-sonnet-5-5",
            provider: "claude",
            routedAccount: "dev@example.com",
            executionTarget: .local,
            createdAt: now
        )
        try store.cacheCodeMessages([msg], threadId: "t1")
        let restoredMsgs = try store.cachedCodeMessages(threadId: "t1")
        XCTAssertEqual(restoredMsgs, [msg])
    }

    func testProjectKindTellsConversationsFromFolders() throws {
        let json = #"[{"id":"p1","memberId":"local","name":"Chats","kind":"chats","workspacePath":"/tmp/chats","defaultTarget":"local","defaultModel":"claude/claude-sonnet-5-5","createdAt":"2026-11-29T00:00:00Z","updatedAt":"2026-11-29T00:00:00Z"},{"id":"p2","memberId":"local","name":"morph","workspacePath":"/Users/dev/project/morph","defaultTarget":"local","defaultModel":"claude/claude-sonnet-5-5","createdAt":"2026-11-29T00:00:00Z","updatedAt":"2026-11-29T00:00:00Z"}]"#
        let projects = try JSONDecoder().decode([CodeProject].self, from: Data(json.utf8))
        XCTAssertEqual(projects.map(\.isConversations), [true, false])
        XCTAssertEqual(try JSONDecoder().decode([CodeProject].self, from: JSONEncoder().encode(projects)), projects)
    }

    func testNewThreadChoicesFollowGitRepo() {
        XCTAssertEqual(CodeNewThreadMode.choices(projectOnMac: true, isGitRepo: true, onGitHub: true), [.local, .worktree])
        XCTAssertEqual(CodeNewThreadMode.choices(projectOnMac: true, isGitRepo: true, onGitHub: false), [.local, .worktree])
        XCTAssertEqual(CodeNewThreadMode.choices(projectOnMac: true, isGitRepo: false, onGitHub: false), [.local])
        XCTAssertEqual(CodeNewThreadMode.worktree.target, .local)
        XCTAssertEqual(CodeNewThreadMode.local.target, .local)
    }

    func testProjectsPairUpByTheirGitHubRepository() {
        func project(_ repoUrl: String?) -> CodeProject {
            CodeProject(id: "p", memberId: "local", name: "morph", workspacePath: "/w", repoUrl: repoUrl, createdAt: "", updatedAt: "")
        }
        XCTAssertEqual(project("https://github.com/example-org/morph").gitHubRepo, "example-org/morph")
        XCTAssertEqual(project("https://github.com/example-org/morph.git/").gitHubRepo, "example-org/morph")
        XCTAssertNil(project("https://gitlab.com/example-org/morph").gitHubRepo)
        XCTAssertNil(project("https://github.com/example-org").gitHubRepo)
        XCTAssertNil(project(nil).gitHubRepo)
    }

    func testReplacingProjectAddsOrUpdatesIt() {
        let first = CodeProject(id: "p1", memberId: "local", name: "morph", workspacePath: "/w", createdAt: "", updatedAt: "")
        let empty = MorphCodeStateSnapshot(memberId: "local", memberOsUser: "dev", hostRuntime: "local", projects: [first], threads: [], approvals: [], artifacts: [], plugins: [], accounts: [], availableModels: [])
        let added = empty.replacingProject(CodeProject(id: "p2", memberId: "local", name: "docs", workspacePath: "/t", createdAt: "", updatedAt: ""))
        XCTAssertEqual(added.projects.map(\.id), ["p2", "p1"])
        let renamed = added.replacingProject(CodeProject(id: "p1", memberId: "local", name: "morph-app", workspacePath: "/w", createdAt: "", updatedAt: ""))
        XCTAssertEqual(renamed.projects.map(\.name), ["docs", "morph-app"])
    }

    func testOnlyLocalBridgeThreadsRunOnTheMac() {
        XCTAssertEqual(CodeExecutionTarget.local.running(onLocalBridge: true), .local)
        XCTAssertEqual(CodeExecutionTarget.cloud.running(onLocalBridge: true), .local)
        XCTAssertEqual(CodeExecutionTarget.local.running(onLocalBridge: false), .cloud)
        XCTAssertEqual(CodeExecutionTarget.cloud.running(onLocalBridge: false), .cloud)
    }

    func testUnknownTargetDefaultsToLocal() throws {
        let json = #"{"id":"t1","projectId":"p1","memberId":"local","title":"Old","model":"claude/claude-sonnet-5-5","provider":"claude","executionTarget":"unknown","status":"idle","unreadCount":0,"createdAt":"2026-11-01T00:00:00Z","updatedAt":"2026-11-01T00:00:00Z"}"#
        let thread = try JSONDecoder().decode(CodeThread.self, from: Data(json.utf8))
        XCTAssertEqual(thread.executionTarget, .local)
        XCTAssertFalse(thread.isArchived)
    }

    func testArchivedThreadKeepsItsArchiveTime() throws {
        let json = #"{"id":"t2","projectId":"p1","memberId":"local","title":"Done","model":"claude/claude-sonnet-5-5","provider":"claude","executionTarget":"local","status":"idle","unreadCount":0,"archivedAt":"2026-11-29T01:00:00Z","createdAt":"2026-11-01T00:00:00Z","updatedAt":"2026-11-29T01:00:00Z"}"#
        let thread = try JSONDecoder().decode(CodeThread.self, from: Data(json.utf8))
        XCTAssertTrue(thread.isArchived)
        let restored = try JSONDecoder().decode(CodeThread.self, from: JSONEncoder().encode(thread))
        XCTAssertEqual(restored.archivedAt, "2026-11-29T01:00:00Z")
        XCTAssertEqual(restored.executionTarget, .local)
    }

    func testCodeModelCatalogCoversAllProviders() {
        XCTAssertEqual(CodeModelOption.displayName(for: "auto"), "Auto")
        XCTAssertEqual(CodeModelOption.displayName(for: "claude/claude-opus-5-5"), "Claude Opus 5.5")
        XCTAssertEqual(CodeModelOption.displayName(for: "codex/gpt-6.3-astra"), "GPT-6.3 Astra")
        XCTAssertEqual(CodeModelOption.displayName(for: "deepseek/deepseek-v4.1-flash-ultrafast"), "DeepSeek Ultrafast")
        XCTAssertEqual(CodeModelOption.displayName(for: "deepseek/deepseek-v4.1-flash-eco"), "DeepSeek Eco")
        XCTAssertEqual(CodeModelOption.displayName(for: "agy/gemini-helium-high"), "Gemini Helium")
    }

    func testDeletedThreadsAndProjectsLeaveTheWorkspace() {
        let now = "2026-11-29T12:00:00Z"
        let thread = { (id: String, project: String) in
            CodeThread(id: id, projectId: project, memberId: "local", title: id, model: "claude/claude-sonnet-5-5", provider: "claude", executionTarget: .local, status: "idle", createdAt: now, updatedAt: now)
        }
        let approval = { (id: String, thread: String, project: String) in
            CodeApproval(id: id, threadId: thread, projectId: project, memberId: "local", target: .local, actionKind: "execute", title: id, summary: "", payload: "", allowThreadAllowed: true, status: "pending", decidedBy: nil, decidedAt: nil, createdAt: now)
        }
        let schedule = { (id: String, project: String, thread: String?) in
            CodeSchedule(id: id, memberId: "local", title: id, prompt: "Check", projectId: project, threadId: thread, rrule: "FREQ=DAILY", model: "claude/claude-sonnet-5-5", enabled: true, nextRunAt: nil, lastRunAt: nil, runs: [], createdAt: now, updatedAt: now)
        }
        let workspace = MorphCodeStateSnapshot(
            memberId: "local",
            projects: [
                CodeProject(id: "p1", memberId: "local", name: "morph", workspacePath: "/w/morph", createdAt: now, updatedAt: now),
                CodeProject(id: "p2", memberId: "local", name: "Chats", kind: "chats", workspacePath: "/w/chats", createdAt: now, updatedAt: now),
            ],
            threads: [thread("t1", "p1"), thread("t2", "p1"), thread("t3", "p2")],
            approvals: [approval("a1", "t1", "p1"), approval("a3", "t3", "p2")],
            artifacts: [],
            plugins: [],
            accounts: [],
            schedules: [schedule("s1", "p1", "t1"), schedule("s2", "p1", nil), schedule("s3", "p2", nil)]
        )

        let withoutThread = workspace.removingThread("t1")
        XCTAssertEqual(withoutThread.threads.map(\.id), ["t2", "t3"])
        XCTAssertEqual(withoutThread.approvals.map(\.id), ["a3"])
        XCTAssertEqual(withoutThread.schedules?.map(\.id), ["s2", "s3"])
        XCTAssertEqual(withoutThread.projects, workspace.projects)

        let withoutProject = workspace.removingProject("p1")
        XCTAssertEqual(withoutProject.projects.map(\.id), ["p2"])
        XCTAssertEqual(withoutProject.threads.map(\.id), ["t3"])
        XCTAssertEqual(withoutProject.approvals.map(\.id), ["a3"])
        XCTAssertEqual(withoutProject.schedules?.map(\.id), ["s3"])

        let renamed = CodeThread(id: "t2", projectId: "p1", memberId: "local", title: "New Name", model: "claude/claude-sonnet-5-5", provider: "claude", executionTarget: .local, status: "idle", createdAt: now, updatedAt: now)
        XCTAssertEqual(workspace.replacingThread(renamed).threads.map(\.title), ["t1", "New Name", "t3"])
        XCTAssertEqual(workspace.replacingThread(thread("t4", "p1")).threads.map(\.id), ["t4", "t1", "t2", "t3"])
    }

    func testLocalStoreForgetsADeletedThreadsMessages() throws {
        let store = try LocalStore(path: ":memory:")
        let message = CodeMessage(id: "m1", threadId: "t1", role: "user", content: "hello", createdAt: "2026-11-29T12:00:00Z")
        try store.cacheCodeMessages([message], threadId: "t1")
        try store.cacheCodeMessages([message], threadId: "t2")
        try store.forgetCodeMessages(threadId: "t1")
        XCTAssertEqual(try store.cachedCodeMessages(threadId: "t1"), [])
        XCTAssertEqual(try store.cachedCodeMessages(threadId: "t2"), [message])
    }

    func testThreadsUpdatedInTheSameSecondKeepOneOrder() {
        let thread = { (id: String, updatedAt: String) in
            CodeThread(id: id, projectId: "p1", memberId: "local", title: id, model: "auto", provider: "auto", executionTarget: .local, status: "idle", createdAt: updatedAt, updatedAt: updatedAt)
        }
        let older = thread("cth-1795958414000000000", "2026-11-29T13:20:13Z")
        let first = thread("cth-1795958414440153000", "2026-11-29T13:20:14Z")
        let second = thread("cth-1795958414524355000", "2026-11-29T13:20:14Z")
        let expected = [second.id, first.id, older.id]
        XCTAssertEqual([first, older, second].sorted(by: CodeThread.newestFirst).map(\.id), expected)
        XCTAssertEqual([second, first, older].sorted(by: CodeThread.newestFirst).map(\.id), expected)
        XCTAssertEqual([older, second, first].sorted(by: CodeThread.newestFirst).map(\.id), expected)
    }

    func testAccessModeAndReasoningEffortRoundTripJSON() throws {
        let now = "2026-11-27T15:00:00Z"
        let thread = CodeThread(
            id: "cth-1",
            projectId: "proj-1",
            memberId: "local",
            title: "Full Access Check",
            model: "claude/claude-sonnet-5-5",
            provider: "claude",
            executionTarget: .local,
            accessMode: .fullAccess,
            reasoningEffort: .xhigh,
            status: "idle",
            createdAt: now,
            updatedAt: now
        )
        let data = try JSONEncoder().encode(thread)
        let decoded = try JSONDecoder().decode(CodeThread.self, from: data)
        XCTAssertEqual(decoded.accessMode, .fullAccess)
        XCTAssertEqual(decoded.reasoningEffort, .xhigh)
        let maxed = try JSONDecoder().decode(CodeReasoningEffort.self, from: Data(#""max""#.utf8))
        XCTAssertEqual(maxed, .max)
        XCTAssertEqual([CodeReasoningEffort.xhigh, .max].map(\.label), ["Extra high", "Max"])
        XCTAssertEqual(CodeAccessMode.fullAccess.label, "Full access")
        XCTAssertEqual(CodeAccessMode.defaultPermissions.label, "Default permissions")
        XCTAssertEqual(CodeAccessMode.plan.label, "Plan")
    }

    func testSupersetModelsRoundTripGitDiffImageAndStreamEvents() throws {
        let gitJSON = """
        {
          "isRepo": true,
          "workspace": "/Users/dev/project/morph",
          "branch": "feat/morph-superset",
          "branches": ["main", "feat/morph-superset"],
          "files": [{"path": "README.md", "status": "M", "additions": 4, "deletions": 1}],
          "diff": "@@ -1 +1 @@\\n-old\\n+new",
          "worktrees": [{"path": "/Users/dev/project/morph", "branch": "main", "head": "abc123", "isMain": true}]
        }
        """.data(using: .utf8)!
        let git = try JSONDecoder().decode(CodeGitStatus.self, from: gitJSON)
        XCTAssertTrue(git.isRepo)
        XCTAssertEqual(git.branch, "feat/morph-superset")
        XCTAssertEqual(git.files.first?.additions, 4)

        let block = CodeTurnBlock(
            id: "blk-img",
            kind: "artifact",
            title: "chart.png",
            artifactId: "art-1",
            artifactKind: "image",
            mimeType: "image/png",
            filePath: "chart.png",
            imageUrl: "/v1/code/artifacts/art-1/content"
        )
        let blockData = try JSONEncoder().encode(block)
        let decodedBlock = try JSONDecoder().decode(CodeTurnBlock.self, from: blockData)
        XCTAssertEqual(decodedBlock.imageUrl, "/v1/code/artifacts/art-1/content")
        XCTAssertEqual(decodedBlock.artifactKind, "image")

        let dynamic = [
            CodeModelOption(id: "ollama/qwen3-coder", name: "Qwen3 Coder", provider: "ollama", detail: "Local", available: true)
        ]
        XCTAssertEqual(CodeModelOption.displayName(for: "ollama/qwen3-coder", dynamic: dynamic), "Qwen3 Coder")
    }

    func testCodeAccountLoginSessionAndExtendedAccountDecode() throws {
        let json = """
        {
          "session": {
            "sessionId": "login-1234",
            "provider": "codex",
            "mode": "device_code",
            "status": "completed",
            "verificationUrl": "https://auth.openai.com/codex/device",
            "userCode": "ABCD-EFGH",
            "needsCodePaste": false,
            "account": {
              "id": "codex-dev-example",
              "provider": "codex",
              "email": "dev@example.com",
              "plan": "team",
              "quota5hPct": 22.5,
              "quota7dPct": 41.0,
              "reset5hAt": "2026-11-29T12:00:00Z",
              "reset7dAt": "2026-12-06T07:00:00Z",
              "quotaUpdatedAt": "2026-11-29T07:45:00Z",
              "estimatedTokens": 0,
              "isOwnerSeat": true,
              "ownerMemberId": "local",
              "paused": false,
              "pinned": true,
              "healthy": true,
              "needsReauth": true,
              "proxyDuplicate": false
            }
          }
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(CodeAccountLoginResponse.self, from: json)
        XCTAssertEqual(decoded.session.mode, "device_code")
        XCTAssertEqual(decoded.session.userCode, "ABCD-EFGH")
        XCTAssertEqual(decoded.session.account?.pinned, true)
        XCTAssertEqual(decoded.session.account?.quota7dPct, 41.0)
        XCTAssertEqual(decoded.session.account?.needsReauth, true)
    }
}
