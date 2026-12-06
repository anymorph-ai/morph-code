import XCTest
@testable import MorphCore

/// A transport written before the parity calls: it knows the older decide, commit and fork calls only.
private actor OlderTransport: MorphTransport {
    private(set) var decisions: [String] = []
    private(set) var commits: [String] = []

    func decideCodeApproval(id: String, decision: String) async throws -> CodeApproval {
        decisions.append(decision)
        return CodeApproval(
            id: id, threadId: "t1", projectId: "p1", memberId: "aaron", target: .local, actionKind: "execute",
            title: "t", summary: "s", payload: "p", allowThreadAllowed: true, status: decision, createdAt: "x"
        )
    }

    func commitCodeGit(projectId: String, threadId: String?, message: String) async throws -> CodeGitCommitResponse {
        commits.append(message)
        return CodeGitCommitResponse(
            ok: true,
            commit: "abc",
            git: CodeGitStatus(isRepo: true, workspace: "/w", branch: "main", branches: [], files: [], diff: "", worktrees: [])
        )
    }
}

final class MorphTransportDefaultsTests: XCTestCase {
    private func isUnsupported(_ error: Error) -> Bool {
        if case SyncError.httpStatus(501, "unsupported") = error { return true }
        return false
    }

    func testOlderTransportsForwardWhatTheyCanAndFailTheRestClearly() async throws {
        let transport = OlderTransport()
        let engine = SyncEngine(store: try LocalStore(path: ":memory:"), transport: transport)

        // A plain decision and a plain commit go through the older calls.
        let approval = try await engine.decideCodeApproval(id: "a1", decision: "allow_once", reason: nil)
        XCTAssertEqual(approval.status, "allow_once")
        let commit = try await engine.commitCodeGit(projectId: "p1", threadId: nil, message: "fix", amend: false)
        XCTAssertEqual(commit.commit, "abc")
        let decisions = await transport.decisions
        let commits = await transport.commits
        XCTAssertEqual(decisions, ["allow_once"])
        XCTAssertEqual(commits, ["fix"])

        // What the older calls cannot carry fails with 501 instead of dropping the note, the prefix or the amend.
        do {
            _ = try await engine.decideCodeApproval(id: "a1", decision: "denied", reason: "아직 아님")
            XCTFail("a note needs the newer call")
        } catch { XCTAssertTrue(isUnsupported(error)) }
        do {
            _ = try await engine.commitCodeGit(projectId: "p1", threadId: nil, message: "fix", amend: true)
            XCTFail("amending needs the newer call")
        } catch { XCTAssertTrue(isUnsupported(error)) }

        let unsupportedCalls: [@Sendable () async throws -> Void] = [
            { _ = try await engine.compactCodeThread(threadId: "t1") },
            { _ = try await engine.exportCodeThread(threadId: "t1") },
            { _ = try await engine.updateCodeThreadPinned(threadId: "t1", pinned: true) },
            { _ = try await engine.fetchCodeApprovalRules() },
            { _ = try await engine.gitPush(projectId: "p1", threadId: nil) },
            { _ = try await engine.gitStash(projectId: "p1", threadId: nil, action: "list") },
            { _ = try await engine.fetchCodeGitPR(projectId: "p1", threadId: nil) },
            { _ = try await engine.fetchCodeWorkspaceTree(projectId: "p1", threadId: nil) },
            { _ = try await engine.fetchCodeSkills() },
            { _ = try await engine.fetchCodeHarnessConfig() },
            { _ = try await engine.fetchCodeProjectScripts(projectId: "p1") },
            { _ = try await engine.fetchCodeDaemonHealth() },
            { _ = try await engine.forkCodeThread(threadId: "t1", upToMessageId: "m1", createWorktree: true) },
            { _ = try await engine.fetchCodeMessagesPage(threadId: "t1", before: "m9") },
        ]
        for call in unsupportedCalls {
            do {
                try await call()
                XCTFail("an older transport cannot do this")
            } catch {
                XCTAssertTrue(isUnsupported(error), "\(error)")
            }
        }
    }
}
