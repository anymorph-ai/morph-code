import XCTest
@testable import MorphCore

final class CodeProjectConfigTests: XCTestCase {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    func testLegacyScriptDecodesWithoutMorphJSONFields() throws {
        let script = try decode(CodeProjectScript.self, #"{"id":"s1","name":"Dev","command":"npm run dev","kind":"dev","runOnWorktree":true}"#)

        XCTAssertEqual(script.id, "s1")
        XCTAssertEqual(script.kind, "dev")
        XCTAssertEqual(script.runOnWorktree, true)
        XCTAssertNil(script.icon)
        XCTAssertNil(script.source)
        XCTAssertNil(script.runOnWorktreeCreate)
        XCTAssertNil(script.async)
        XCTAssertNil(script.previewUrl)
        XCTAssertFalse(script.isFromRepoConfig)
        XCTAssertTrue(script.runsOnWorktreeCreate)
    }

    func testMorphJSONScriptDecodesEveryField() throws {
        let script = try decode(CodeProjectScript.self, #"""
        {"id":"web","name":"Web","command":"pnpm dev","kind":"dev","icon":"play","source":"morph.json",
         "runOnWorktreeCreate":true,"async":false,"stopOnSettle":true,"runOnSettle":false,
         "previewUrl":"http://localhost:3000","autoOpenPreview":true}
        """#)

        XCTAssertEqual(script.icon, "play")
        XCTAssertEqual(script.source, "morph.json")
        XCTAssertEqual(script.runOnWorktreeCreate, true)
        XCTAssertEqual(script.async, false)
        XCTAssertEqual(script.stopOnSettle, true)
        XCTAssertEqual(script.runOnSettle, false)
        XCTAssertEqual(script.previewUrl, "http://localhost:3000")
        XCTAssertEqual(script.autoOpenPreview, true)
        XCTAssertNil(script.runOnWorktree)
        XCTAssertTrue(script.isFromRepoConfig)
        XCTAssertTrue(script.runsOnWorktreeCreate)
    }

    func testScriptWithoutWorktreeFlagsDoesNotRunOnWorktreeCreate() {
        let script = CodeProjectScript(id: "s", name: "Lint", command: "npm run lint", kind: "lint")
        XCTAssertFalse(script.runsOnWorktreeCreate)
        XCTAssertFalse(script.isFromRepoConfig)
    }

    func testLegacyScriptEncodesWithoutNewKeys() throws {
        let script = CodeProjectScript(id: "s", name: "Test", command: "swift test", kind: "test")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(script)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["id", "name", "command", "kind"])
    }

    func testProjectDecodesConfigOverridesAndStaysCompatible() throws {
        let legacy = try decode(CodeProject.self, #"""
        {"id":"p1","memberId":"aaron","name":"morph","workspacePath":"/w","defaultTarget":"local",
         "defaultModel":"m","createdAt":"x","updatedAt":"y"}
        """#)
        XCTAssertNil(legacy.autoCleanupWorktreeOnSettle)
        XCTAssertNil(legacy.defaultThreadEnvMode)

        let project = try decode(CodeProject.self, #"""
        {"id":"p1","memberId":"aaron","name":"morph","workspacePath":"/w","defaultTarget":"local",
         "defaultModel":"m","createdAt":"x","updatedAt":"y",
         "autoCleanupWorktreeOnSettle":true,"defaultThreadEnvMode":"worktree"}
        """#)
        XCTAssertEqual(project.autoCleanupWorktreeOnSettle, true)
        XCTAssertEqual(project.defaultThreadEnvMode, "worktree")
    }

    func testProjectConfigDecodesFullResponse() throws {
        let config = try decode(CodeProjectConfig.self, #"""
        {"defaultThreadEnvMode":"worktree","iconPath":"assets/icon.png","worktreeSubmodules":"recursive",
         "worktreeSparsePatternsPath":".morph/sparse","autoCleanupWorktreeOnSettle":true,"hasRepoConfig":true,
         "scripts":[{"id":"setup","name":"Setup","command":"pnpm i","kind":"setup","source":"morph.json","runOnWorktreeCreate":true}]}
        """#)

        XCTAssertEqual(config.defaultThreadEnvMode, "worktree")
        XCTAssertEqual(config.iconPath, "assets/icon.png")
        XCTAssertEqual(config.worktreeSubmodules, "recursive")
        XCTAssertEqual(config.worktreeSparsePatternsPath, ".morph/sparse")
        XCTAssertTrue(config.autoCleanupWorktreeOnSettle)
        XCTAssertTrue(config.hasRepoConfig)
        XCTAssertNil(config.configError)
        XCTAssertEqual(config.scripts.map(\.id), ["setup"])
        XCTAssertTrue(config.scripts[0].isFromRepoConfig)
        XCTAssertTrue(config.scripts[0].runsOnWorktreeCreate)
    }

    func testProjectConfigDefaultsMissingFieldsAndKeepsConfigError() throws {
        let config = try decode(CodeProjectConfig.self, #"{"configError":"morph.json: unexpected end of JSON input"}"#)

        XCTAssertFalse(config.autoCleanupWorktreeOnSettle)
        XCTAssertFalse(config.hasRepoConfig)
        XCTAssertEqual(config.scripts, [])
        XCTAssertEqual(config.configError, "morph.json: unexpected end of JSON input")
    }

    func testConfigPatchEncodesOnlySetFields() throws {
        let patch = CodeProjectConfigPatch(autoCleanupWorktreeOnSettle: true)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(patch)) as? [String: Any])
        XCTAssertEqual(object.count, 1)
        XCTAssertEqual(object["autoCleanupWorktreeOnSettle"] as? Bool, true)
    }

    func testConfigUpdateResponseDecodesProjectAndConfig() throws {
        let response = try decode(CodeProjectConfigUpdateResponse.self, #"""
        {"project":{"id":"p1","memberId":"aaron","name":"morph","workspacePath":"/w","defaultTarget":"cloud",
                    "defaultModel":"m","createdAt":"x","updatedAt":"y","autoCleanupWorktreeOnSettle":false},
         "config":{"autoCleanupWorktreeOnSettle":false,"hasRepoConfig":false,"scripts":[]}}
        """#)

        XCTAssertEqual(response.project?.id, "p1")
        XCTAssertEqual(response.project?.autoCleanupWorktreeOnSettle, false)
        XCTAssertFalse(response.config.autoCleanupWorktreeOnSettle)
    }

    func testWorktreeCleanupResultDecodesEntriesAndGit() throws {
        let result = try decode(CodeWorktreeCleanupResult.self, #"""
        {"cleaned":[{"threadId":"t1","worktreePath":"/w/.worktrees/a","branch":"morph/a","status":"cleaned"}],
         "skipped":[{"threadId":"t2","worktreePath":"/w/.worktrees/b","status":"skipped_dirty","reason":"uncommitted changes"}],
         "git":{"isRepo":true,"workspace":"/w","branch":"main","branches":["main"],"files":[],"diff":"","worktrees":[]}}
        """#)

        XCTAssertEqual(result.cleaned.count, 1)
        XCTAssertEqual(result.cleaned[0].id, "t1:/w/.worktrees/a")
        XCTAssertEqual(result.cleaned[0].branch, "morph/a")
        XCTAssertEqual(result.skipped.count, 1)
        XCTAssertEqual(result.skipped[0].status, "skipped_dirty")
        XCTAssertEqual(result.skipped[0].reason, "uncommitted changes")
        XCTAssertNil(result.skipped[0].branch)
        XCTAssertEqual(result.git?.branch, "main")
    }

    func testWorktreeCleanupResultToleratesMissingListsAndNullGit() throws {
        let result = try decode(CodeWorktreeCleanupResult.self, #"{"git":null}"#)
        XCTAssertEqual(result.cleaned, [])
        XCTAssertEqual(result.skipped, [])
        XCTAssertNil(result.git)
    }
}
