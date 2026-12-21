import Foundation
import XCTest
@testable import MorphCore

// ENG-7636: multi-repo project and thread JSON shapes.
final class CodeMultiRepoTests: XCTestCase {
    private let projectJSON = """
    {"id":"p1","memberId":"m1","name":"morph","workspacePath":"/w/morph","defaultTarget":"cloud",
     "defaultModel":"auto","createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z"
    """

    private let threadJSON = """
    {"id":"t1","projectId":"p1","memberId":"m1","title":"T","model":"auto","provider":"codex",
     "executionTarget":"cloud","branch":"feat/x","status":"idle","unreadCount":0,
     "createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z"
    """

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    func testProjectWithoutAdditionalReposDecodesNil() throws {
        let project = try decode(CodeProject.self, projectJSON + "}")
        XCTAssertNil(project.additionalRepos)
    }

    func testProjectWithAdditionalReposRoundTrips() throws {
        let json = projectJSON + #","additionalRepos":[{"id":"r1","name":"web","path":"/w/web","defaultBranch":"main","addedAt":"2026-01-02T00:00:00Z"}]}"#
        let project = try decode(CodeProject.self, json)
        XCTAssertEqual(project.additionalRepos, [
            CodeProjectRepo(id: "r1", name: "web", path: "/w/web", defaultBranch: "main", addedAt: "2026-01-02T00:00:00Z"),
        ])
        let again = try JSONDecoder().decode(CodeProject.self, from: JSONEncoder().encode(project))
        XCTAssertEqual(again, project)
    }

    func testThreadWithoutAdditionalWorktreesDecodesNil() throws {
        let thread = try decode(CodeThread.self, threadJSON + "}")
        XCTAssertNil(thread.additionalWorktrees)
    }

    func testThreadWithAdditionalWorktreesRoundTrips() throws {
        let json = threadJSON + #","additionalWorktrees":[{"repoId":"r1","name":"web","repoPath":"/w/web","worktreePath":"/w/.wt/web-x","branch":"feat/x","baseBranch":"main"}]}"#
        let thread = try decode(CodeThread.self, json)
        let worktree = try XCTUnwrap(thread.additionalWorktrees?.first)
        XCTAssertEqual(worktree.id, "r1")
        XCTAssertEqual(worktree.worktreePath, "/w/.wt/web-x")
        XCTAssertEqual(worktree.baseBranch, "main")
        let again = try JSONDecoder().decode(CodeThread.self, from: JSONEncoder().encode(thread))
        XCTAssertEqual(again.additionalWorktrees, thread.additionalWorktrees)
    }

    func testProjectReposResponseDecodes() throws {
        let json = #"{"primary":{"id":"primary","name":"morph","path":"/w/morph"},"additionalRepos":[{"id":"r1","name":"web","path":"/w/web"}]}"#
        let res = try decode(CodeProjectReposResponse.self, json)
        XCTAssertEqual(res.primary, CodeProjectPrimaryRepo(name: "morph", path: "/w/morph"))
        XCTAssertEqual(res.additionalRepos.map(\.id), ["r1"])
        XCTAssertNil(res.additionalRepos.first?.defaultBranch)
    }
}
