import Foundation
import XCTest
@testable import MorphCore

final class CodeWorkspaceSnapshotTests: XCTestCase {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    func testDecodesEmptyListEnvelope() throws {
        let list = try decode(CodeWorkspaceSnapshotListResponse.self, #"{"snapshots":[]}"#)
        XCTAssertTrue(list.snapshots.isEmpty)
        XCTAssertTrue(try decode(CodeWorkspaceSnapshotListResponse.self, "{}").snapshots.isEmpty)
    }

    func testDecodesSnapshotWithAllFields() throws {
        let json = #"""
        {"snapshots":[{"id":"snap_1","projectId":"p1","threadId":"t1","memberId":"m1","title":"Before refactor",
        "note":"green tests","branch":"main","headSha":"abc","treeSha":"def","fileCount":3,"insertions":10,
        "deletions":2,"autoBeforeRestore":true,"skipped":["node_modules"],"createdAt":"2026-12-11T09:00:00Z"}]}
        """#
        let s = try XCTUnwrap(try decode(CodeWorkspaceSnapshotListResponse.self, json).snapshots.first)
        XCTAssertEqual(s.id, "snap_1")
        XCTAssertEqual(s.memberId, "m1")
        XCTAssertEqual(s.note, "green tests")
        XCTAssertEqual(s.branch, "main")
        XCTAssertEqual(s.fileCount, 3)
        XCTAssertEqual(s.insertions, 10)
        XCTAssertEqual(s.deletions, 2)
        XCTAssertTrue(s.autoBeforeRestore)
        XCTAssertEqual(s.skipped, ["node_modules"])
    }

    func testDecodesSnapshotWithoutOptionalFields() throws {
        let json = #"{"snapshot":{"id":"snap_2","projectId":"p1","threadId":"t1","title":"Bare","createdAt":"2026-12-11T09:00:00Z"}}"#
        let s = try decode(CodeWorkspaceSnapshotResponse.self, json).snapshot
        XCTAssertEqual(s.title, "Bare")
        XCTAssertNil(s.memberId)
        XCTAssertNil(s.note)
        XCTAssertNil(s.branch)
        XCTAssertNil(s.skipped)
        XCTAssertEqual(s.fileCount, 0)
        XCTAssertFalse(s.autoBeforeRestore)
    }

    func testDecodesTruncatedDiff() throws {
        let json = #"""
        {"diff":{"snapshotId":"snap_1","files":[{"path":"a.swift","status":"M","additions":4,"deletions":1}],
        "patch":"diff --git a/a.swift b/a.swift","truncated":true,"insertions":4,"deletions":1}}
        """#
        let diff = try decode(CodeWorkspaceSnapshotDiffResponse.self, json).diff
        XCTAssertEqual(diff.snapshotId, "snap_1")
        XCTAssertEqual(diff.files.map(\.path), ["a.swift"])
        XCTAssertTrue(diff.truncated)
        XCTAssertEqual(diff.insertions, 4)
        XCTAssertEqual(diff.deletions, 1)
        XCTAssertFalse(try decode(CodeWorkspaceSnapshotDiff.self, #"{"snapshotId":"s"}"#).truncated)
    }

    func testDecodesUnchangedRestore() throws {
        let json = #"{"snapshot":{"id":"snap_1","title":"A","createdAt":"x"},"restored":[],"unchanged":true}"#
        let result = try decode(CodeWorkspaceSnapshotRestoreResult.self, json)
        XCTAssertTrue(result.unchanged)
        XCTAssertNil(result.backupSnapshot)
        XCTAssertTrue(result.restored.isEmpty)
        XCTAssertNil(result.conflicts)
    }

    func testDecodesRestoreWithBackup() throws {
        let json = #"""
        {"snapshot":{"id":"snap_1","title":"A","createdAt":"x"},
        "backupSnapshot":{"id":"snap_bk","title":"Before restoring A","autoBeforeRestore":true,"createdAt":"y"},
        "restored":["a.swift","b.swift"],"conflicts":["c.swift"],"skipped":["big.bin"]}
        """#
        let result = try decode(CodeWorkspaceSnapshotRestoreResult.self, json)
        XCTAssertFalse(result.unchanged)
        XCTAssertEqual(result.backupSnapshot?.id, "snap_bk")
        XCTAssertEqual(result.backupSnapshot?.autoBeforeRestore, true)
        XCTAssertEqual(result.restored, ["a.swift", "b.swift"])
        XCTAssertEqual(result.conflicts, ["c.swift"])
        XCTAssertEqual(result.skipped, ["big.bin"])
    }
}
