import Foundation
import XCTest
@testable import MorphCore

final class CodeThreadOptimisticTests: XCTestCase {
    private func makeSideChat() -> CodeThread {
        var thread = CodeThread(
            id: "side-1",
            projectId: "proj-1",
            memberId: "seongyun",
            title: "Side Chat",
            model: "agy/gemini-4-neon-medium",
            provider: "agy",
            executionTarget: .local,
            accessMode: .fullAccess,
            reasoningEffort: .medium,
            branch: "feat/side-chat",
            baseBranch: "main",
            worktreePath: "/tmp/wt",
            status: "idle",
            pinned: false,
            unreadCount: 0,
            queue: [CodeQueuedPrompt(id: "q-1", prompt: "queued", createdAt: "2026-12-17T00:00:00Z")],
            createdAt: "2026-12-17T00:00:00Z",
            updatedAt: "2026-12-17T00:01:00Z",
            parentThreadId: "parent-1",
            parentToolCallId: "tool-call-1",
            subagentRole: nil,
            linkedPRs: [CodeLinkedPR(number: 671, repo: "anymorph-ai/morph", url: "https://github.com/anymorph-ai/morph/pull/671")],
            linkedIssues: [CodeLinkedIssue(key: "ENG-8255", url: "https://linear.app/example/issue/ENG-8255")],
            nextPrompt: "Follow up",
            memoryMode: .teamOnly,
            memoryTokens: 1200,
            sharedMemoryTokens: 800,
            personalMemoryTokens: 400,
            memoryUpdatedAt: "2026-12-17T00:00:30Z",
            kind: "side",
            goal: CodeThreadGoal(text: "Keep side chat open", status: .active, criteria: ["kind preserved"], iteration: 1, createdAt: "2026-12-17T00:00:00Z", updatedAt: "2026-12-17T00:00:30Z"),
            messageRevision: 4
        )
        thread.additionalWorktrees = [
            CodeThreadWorktree(
                repoId: "repo-2",
                name: "sample-web",
                repoPath: "/tmp/sample-web",
                worktreePath: "/tmp/wt-2",
                branch: "feat/side-chat",
                baseBranch: "main"
            )
        ]
        return thread
    }

    func testSideChatPreservesKindAndParentWhenUpdatingComposerSettings() {
        let side = makeSideChat()
        XCTAssertTrue(side.isSideChat)

        let updated = side.withOptimistic(
            model: "claude/claude-opus-5-5",
            reasoningEffort: .xhigh,
            accessMode: .plan
        )

        XCTAssertEqual(updated.kind, "side")
        XCTAssertTrue(updated.isSideChat)
        XCTAssertEqual(updated.parentThreadId, "parent-1")
        XCTAssertEqual(updated.model, "claude/claude-opus-5-5")
        XCTAssertEqual(updated.reasoningEffort, .xhigh)
        XCTAssertEqual(updated.accessMode, .plan)
        XCTAssertEqual(updated.title, side.title)
        XCTAssertEqual(updated.queue, side.queue)
    }

    func testWithOptimisticPreservesAllMetadataFields() {
        let original = makeSideChat()
        let updated = original.withOptimistic(title: "Renamed Side Chat")

        XCTAssertEqual(updated.title, "Renamed Side Chat")
        XCTAssertEqual(updated.kind, original.kind)
        XCTAssertEqual(updated.parentThreadId, original.parentThreadId)
        XCTAssertEqual(updated.parentToolCallId, original.parentToolCallId)
        XCTAssertEqual(updated.subagentRole, original.subagentRole)
        XCTAssertEqual(updated.memoryMode, original.memoryMode)
        XCTAssertEqual(updated.memoryTokens, original.memoryTokens)
        XCTAssertEqual(updated.sharedMemoryTokens, original.sharedMemoryTokens)
        XCTAssertEqual(updated.personalMemoryTokens, original.personalMemoryTokens)
        XCTAssertEqual(updated.memoryUpdatedAt, original.memoryUpdatedAt)
        XCTAssertEqual(updated.goal, original.goal)
        XCTAssertEqual(updated.additionalWorktrees, original.additionalWorktrees)
        XCTAssertEqual(updated.linkedPRs, original.linkedPRs)
        XCTAssertEqual(updated.linkedIssues, original.linkedIssues)
        XCTAssertEqual(updated.nextPrompt, original.nextPrompt)
        XCTAssertEqual(updated.messageRevision, original.messageRevision)
    }

    func testWithOptimisticQueueUpdateAndExplicitNilClear() {
        let side = makeSideChat()
        let replacement = [CodeQueuedPrompt(id: "q-2", prompt: "second", createdAt: "2026-12-17T00:02:00Z")]

        let unchanged = side.withOptimistic(model: "codex/gpt-6.2-sol")
        XCTAssertEqual(unchanged.queue, side.queue)
        XCTAssertTrue(unchanged.isSideChat)

        let replaced = side.withOptimistic(queue: replacement)
        XCTAssertEqual(replaced.queue, replacement)
        XCTAssertTrue(replaced.isSideChat)

        let cleared = side.withOptimistic(queue: .some(nil))
        XCTAssertNil(cleared.queue)
        XCTAssertTrue(cleared.isSideChat)
    }

    func testWithOptimisticNoOpReturnsEqualCopy() {
        let side = makeSideChat()
        XCTAssertEqual(side.withOptimistic(), side)
    }
}
