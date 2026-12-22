import XCTest
@testable import MorphCore

final class CodeComposerSettingsSyncTests: XCTestCase {
    private typealias Selection = CodeComposerSettingsSync.Selection

    private func thread(
        id: String = "t1",
        model: String = "agy/gemini-4-neon-medium",
        effort: String? = "medium",
        access: String? = "full_access",
        updatedAt: String = "2026-12-10T00:00:00Z"
    ) throws -> CodeThread {
        var fields = [
            #""id":"\#(id)""#, #""projectId":"p1""#, #""memberId":"aaron""#, #""title":"T""#,
            #""model":"\#(model)""#, #""provider":"agy""#, #""executionTarget":"cloud""#, #""status":"idle""#,
            #""unreadCount":0"#, #""createdAt":"2026-12-01T00:00:00Z""#, #""updatedAt":"\#(updatedAt)""#,
        ]
        if let effort { fields.append(#""reasoningEffort":"\#(effort)""#) }
        if let access { fields.append(#""accessMode":"\#(access)""#) }
        return try JSONDecoder().decode(CodeThread.self, from: Data("{\(fields.joined(separator: ","))}".utf8))
    }

    private let showingPrevious = Selection(model: "agy/gemini-4-neon-medium", effort: .medium, accessMode: .fullAccess)

    /// A model picked or switched to on another device reaches this composer showing the same thread.
    func testModelChangedElsewhereIsFollowed() throws {
        let next = CodeComposerSettingsSync.followedSelection(
            previous: try thread(),
            current: try thread(model: "claude/claude-opus-5-5", effort: "high"),
            composer: showingPrevious
        )
        XCTAssertEqual(next, Selection(model: "claude/claude-opus-5-5", effort: .high, accessMode: .fullAccess))
    }

    func testPermissionChangedElsewhereIsFollowed() throws {
        let next = CodeComposerSettingsSync.followedSelection(
            previous: try thread(),
            current: try thread(access: "plan"),
            composer: showingPrevious
        )
        XCTAssertEqual(next?.accessMode, .plan)
    }

    /// A pick on this device that is not sent yet stays when another update arrives.
    func testLocalUnsentPickStays() throws {
        let localPick = Selection(model: "codex/gpt-6.2-sol", effort: .medium, accessMode: .fullAccess)
        XCTAssertNil(CodeComposerSettingsSync.followedSelection(
            previous: try thread(),
            current: try thread(model: "claude/claude-opus-5-5"),
            composer: localPick
        ))
    }

    /// An update that moved only other fields leaves the composer alone.
    func testUnrelatedUpdateIsIgnored() throws {
        let localPick = Selection(model: "codex/gpt-6.2-sol", effort: .low, accessMode: .plan)
        XCTAssertNil(CodeComposerSettingsSync.followedSelection(
            previous: try thread(),
            current: try thread(updatedAt: "2026-12-10T00:05:00Z"),
            composer: localPick
        ))
    }

    /// Opening another thread is handled by thread selection, not by this check.
    func testDifferentThreadOrNoPreviousIsIgnored() throws {
        XCTAssertNil(CodeComposerSettingsSync.followedSelection(previous: nil, current: try thread(), composer: showingPrevious))
        XCTAssertNil(CodeComposerSettingsSync.followedSelection(
            previous: try thread(id: "t0"),
            current: try thread(model: "claude/claude-opus-5-5"),
            composer: showingPrevious
        ))
    }

    /// An older server that leaves effort or permission out does not clear what the composer shows.
    func testMissingEffortOrPermissionKeepsTheComposerValue() throws {
        let next = CodeComposerSettingsSync.followedSelection(
            previous: try thread(),
            current: try thread(model: "claude/claude-opus-5-5", effort: nil, access: nil),
            composer: showingPrevious
        )
        XCTAssertEqual(next, Selection(model: "claude/claude-opus-5-5", effort: .medium, accessMode: .fullAccess))
    }

    /// This device's own save coming back already matches the composer.
    func testOwnSaveEchoIsIgnored() throws {
        let pick = Selection(model: "claude/claude-opus-5-5", effort: .high, accessMode: .fullAccess)
        XCTAssertNil(CodeComposerSettingsSync.followedSelection(
            previous: try thread(),
            current: try thread(model: "claude/claude-opus-5-5", effort: "high"),
            composer: pick
        ))
    }
}
