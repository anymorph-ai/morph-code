import Foundation
import XCTest
@testable import MorphCore

final class CodeMemoryTests: XCTestCase {
    override func invokeTest() {
        MorphLocalization.withLanguage(.ko) { super.invokeTest() }
    }

    func testCodeMemoryCommandParsing() {
        XCTAssertNil(CodeMemoryCommand.parse("hello world"))
        XCTAssertNil(CodeMemoryCommand.parse("/memoryleak"))

        XCTAssertEqual(CodeMemoryCommand.parse("/memory"), .openSettings)
        XCTAssertEqual(CodeMemoryCommand.parse("  /MEMORY  "), .openSettings)
        XCTAssertEqual(CodeMemoryCommand.parse("/memory on"), .setMode(.inherit))
        XCTAssertEqual(CodeMemoryCommand.parse("/memory readonly"), .setMode(.readOnly))
        XCTAssertEqual(CodeMemoryCommand.parse("/memory read_only"), .setMode(.readOnly))
        XCTAssertEqual(CodeMemoryCommand.parse("/memory teamonly"), .setMode(.teamOnly))
        XCTAssertEqual(CodeMemoryCommand.parse("/memory team_only"), .setMode(.teamOnly))
        XCTAssertEqual(CodeMemoryCommand.parse("/memory off"), .setMode(.off))
        XCTAssertEqual(CodeMemoryCommand.parse("/memory remember 항상 pnpm 사용"), .remember("항상 pnpm 사용"))
        XCTAssertEqual(CodeMemoryCommand.parse("/memory propose 배포 전 마이그레이션 실행"), .share("배포 전 마이그레이션 실행"))
        XCTAssertEqual(CodeMemoryCommand.parse("/memory share use pnpm workspace"), .share("use pnpm workspace"))
        XCTAssertEqual(CodeMemoryCommand.parse("/memory 제안 CI 먼저 확인"), .share("CI 먼저 확인"))
        XCTAssertEqual(CodeMemoryCommand.parse("/memory 공유 운영 DB는 Admin API로 조회"), .share("운영 DB는 Admin API로 조회"))
        XCTAssertEqual(CodeMemoryCommand.parse("/memory forget npm"), .forget("npm"))
        XCTAssertEqual(CodeMemoryCommand.parse("/memory consolidate"), .consolidate(force: false))
        XCTAssertEqual(CodeMemoryCommand.parse("/memory consolidate force"), .consolidate(force: true))

        if case .help = CodeMemoryCommand.parse("/memory remember") {
            // expected
        } else {
            XCTFail("Expected help for empty remember")
        }
        if case .help = CodeMemoryCommand.parse("/memory propose   ") {
            // expected
        } else {
            XCTFail("Expected help for empty propose")
        }
        if case .help = CodeMemoryCommand.parse("/memory 공유") {
            // expected
        } else {
            XCTFail("Expected help for empty 공유")
        }
        if case .help = CodeMemoryCommand.parse("/memory forget   ") {
            // expected
        } else {
            XCTFail("Expected help for empty forget")
        }
    }

    func testCodeThreadMemoryFieldsRoundTripInLocalStore() throws {
        let store = try LocalStore(path: ":memory:")
        let thread = CodeThread(
            id: "cth-mem-1",
            projectId: "proj-1",
            memberId: "aaron",
            title: "Memory Test",
            model: "agy/gemini-4-neon-medium",
            provider: "agy",
            executionTarget: .local,
            status: "idle",
            createdAt: "2026-12-08T10:00:00Z",
            updatedAt: "2026-12-08T10:05:00Z",
            memoryMode: .teamOnly,
            memoryTokens: 640,
            sharedMemoryTokens: 420,
            personalMemoryTokens: 220,
            memoryUpdatedAt: "2026-12-08T10:01:00Z"
        )
        let project = CodeProject(
            id: "proj-1",
            memberId: "aaron",
            name: "morph",
            workspacePath: "/tmp/morph",
            createdAt: "2026-12-08T10:00:00Z",
            updatedAt: "2026-12-08T10:00:00Z"
        )
        let snapshot = MorphCodeStateSnapshot(
            memberId: "aaron",
            projects: [project],
            threads: [thread],
            approvals: [],
            artifacts: [],
            plugins: [],
            accounts: []
        )
        try store.cacheMacCodeState(snapshot)
        let loaded = try XCTUnwrap(store.cachedMacCodeState())
        XCTAssertEqual(loaded.threads.count, 1)
        XCTAssertEqual(loaded.threads[0].memoryMode, .teamOnly)
        XCTAssertEqual(loaded.threads[0].memoryTokens, 640)
        XCTAssertEqual(loaded.threads[0].sharedMemoryTokens, 420)
        XCTAssertEqual(loaded.threads[0].personalMemoryTokens, 220)
        XCTAssertEqual(loaded.threads[0].memoryUpdatedAt, "2026-12-08T10:01:00Z")
    }

    func testCodeMemoryItemShareSuggestedBackwardCompatibility() throws {
        let legacyJSON = """
        {
          "id": "mem-1",
          "scope": "global",
          "kind": "fact",
          "title": "Use pnpm",
          "content": "Always run pnpm test",
          "confidence": 0.9,
          "stability": "durable",
          "source": "manual",
          "pinned": true,
          "status": "active",
          "confirmCount": 1,
          "usageCount": 0
        }
        """.data(using: .utf8)!
        let legacy = try JSONDecoder().decode(CodeMemoryItem.self, from: legacyJSON)
        XCTAssertNil(legacy.shareSuggested)
        XCTAssertNil(legacy.shareReason)

        let suggested = CodeMemoryItem(
            id: "mem-2",
            scope: .project,
            repoKey: "morph-1",
            kind: .workflow,
            title: "Run swift test",
            content: "Verify MorphCore via swift test",
            shareSuggested: true,
            shareReason: "팀 공용 빌드 규칙"
        )
        let rt = try JSONDecoder().decode(CodeMemoryItem.self, from: try JSONEncoder().encode(suggested))
        XCTAssertEqual(rt.shareSuggested, true)
        XCTAssertEqual(rt.shareReason, "팀 공용 빌드 규칙")
    }

    func testCodeMemoryModelsDecodeFromDaemonJSON() throws {
        let statusJSON = """
        {
          "enabled": true,
          "pendingExtractCount": 2,
          "unconsolidatedCount": 3,
          "totalItems": 14,
          "activeItems": 12,
          "pinnedItems": 4,
          "suggestedPruneCount": 1,
          "rolloutCount": 7,
          "snapshotCount": 3,
          "lastExtractAt": "2026-12-08T09:55:00Z",
          "lastConsolidateAt": "2026-12-08T09:30:00Z",
          "agyQuotaRemainingPct": 68.5,
          "agyQuotaGuardBlocked": false,
          "minAgyQuotaPct": 20,
          "consolidating": false,
          "extracting": false,
          "repoKeys": ["morph-1234567890ab"]
        }
        """.data(using: .utf8)!
        let status = try JSONDecoder().decode(CodeMemoryStatus.self, from: statusJSON)
        XCTAssertTrue(status.enabled)
        XCTAssertEqual(status.activeItems, 12)
        XCTAssertEqual(status.pinnedItems, 4)
        XCTAssertEqual(status.suggestedPruneCount, 1)
        XCTAssertEqual(status.agyQuotaRemainingPct, 68.5)
        XCTAssertEqual(status.repoKeys, ["morph-1234567890ab"])
    }
}
