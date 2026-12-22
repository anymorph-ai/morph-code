import Foundation
import XCTest
@testable import MorphCore

final class CodeContextReferenceTests: XCTestCase {
    override func invokeTest() {
        MorphLocalization.withLanguage(.en) { super.invokeTest() }
    }

    // MARK: Sanitizing

    func testSanitizedTrimsDedupesAndDropsUnknownOrEmpty() {
        let refs = [
            CodeContextReference(kind: " Thread ", id: " t1 ", label: "  Fix login  "),
            CodeContextReference(kind: .thread, id: "t1", label: "Fix login again"),
            CodeContextReference(kind: "issue", id: "i1", label: "Unknown kind"),
            CodeContextReference(kind: .thread, id: "   ", label: "No id"),
            CodeContextReference(kind: .pr, id: "", label: "Add refs", url: "javascript:alert(1)", number: 42),
            CodeContextReference(kind: .pr, id: "", label: "No number", number: 0),
            CodeContextReference(kind: .project, id: "p1", label: "morph", workspacePath: "  /ws/morph  "),
        ]

        let clean = CodeContextReference.sanitized(refs)

        XCTAssertEqual(clean.map(\.key), ["thread:t1", "pr:42", "project:p1"])
        XCTAssertEqual(clean[0].kind, "thread")
        XCTAssertEqual(clean[0].label, "Fix login", "the first of a repeated kind and id wins")
        XCTAssertEqual(clean[1].number, 42)
        XCTAssertNil(clean[1].url, "only http(s) URLs pass")
        XCTAssertEqual(clean[2].workspacePath, "/ws/morph")
    }

    func testSanitizedCapsAtMaxCountAndCutsLongText() {
        let refs = (0..<20).map { CodeContextReference(kind: .thread, id: "t\($0)", label: "Thread \($0)") }
        let clean = CodeContextReference.sanitized(refs)
        XCTAssertEqual(CodeContextReference.maxCount, 12)
        XCTAssertEqual(clean.count, 12)
        XCTAssertEqual(clean.last?.id, "t11")

        let long = String(repeating: "a", count: 300)
        let cut = CodeContextReference.sanitized([CodeContextReference(kind: .project, id: "p1", label: long, title: long)])
        XCTAssertEqual(cut.first?.label.count, CodeContextReference.maxCharacters)
        XCTAssertEqual(cut.first?.title?.count, CodeContextReference.maxCharacters)
    }

    func testSanitizedDropsEverythingWhenEmpty() {
        XCTAssertEqual(CodeContextReference.sanitized([]), [])
        XCTAssertEqual(CodeContextReference.sanitized([CodeContextReference(kind: "", id: "x", label: "x")]), [])
    }

    // MARK: Chips

    func testChipLabelAndSystemImageForEveryKind() {
        let thread = CodeContextReference(kind: .thread, id: "t1", label: "fix", title: "Fix login")
        XCTAssertEqual(thread.chipLabel, "@Fix login")
        XCTAssertEqual(thread.systemImage, "bubble.left")

        let pr = CodeContextReference(kind: .pr, id: "42", label: "Add refs", number: 42)
        XCTAssertEqual(pr.chipLabel, "#42 Add refs")
        XCTAssertEqual(pr.systemImage, "arrow.triangle.pull")
        XCTAssertEqual(CodeContextReference(kind: .pr, id: "7", label: "").chipLabel, "#7")

        let project = CodeContextReference(kind: .project, id: "p1", label: "morph", title: "Morph Repo")
        XCTAssertEqual(project.chipLabel, "@morph", "a project reads as its label first")
        XCTAssertEqual(project.systemImage, "folder")

        let model = CodeContextReference(kind: .model, id: "m1", label: "", modelId: "gpt-5")
        XCTAssertEqual(model.chipLabel, "@gpt-5")
        XCTAssertEqual(model.systemImage, "cpu")

        let unknown = CodeContextReference(kind: "issue", id: "i1", label: "Bug")
        XCTAssertEqual(unknown.systemImage, "at")
        XCTAssertEqual(unknown.chipLabel, "@Bug")
    }

    func testPullRequestSummaryBecomesReference() {
        let summary = CodeGitPRSummary(number: 9, title: "Ship it", state: "OPEN", url: "https://github.com/o/r/pull/9", headRefName: "feat/ship")
        let ref = CodeContextReference(pullRequest: summary)
        XCTAssertEqual(ref.kindValue, .pr)
        XCTAssertEqual(ref.id, "9")
        XCTAssertEqual(ref.branch, "feat/ship")
        XCTAssertEqual(ref.chipLabel, "#9 Ship it")
    }

    // MARK: Inlining for older daemons

    func testInlinedWritesReferencedContextBlockBeforeRequest() {
        let refs = [
            CodeContextReference(kind: .thread, id: "t1", label: "Fix login", branch: "fix/login"),
            CodeContextReference(kind: .pr, id: "42", label: "Add refs", title: "Add refs", url: "https://github.com/o/r/pull/42", number: 42, branch: "feat/refs"),
            CodeContextReference(kind: .project, id: "p1", label: "morph", workspacePath: "/ws/morph"),
            CodeContextReference(kind: .model, id: "gpt-5", label: "GPT-5", modelId: "gpt-5"),
        ]

        let prompt = CodeContextReference.inlined(refs, into: "  Review this  \n")

        XCTAssertEqual(prompt, """
        [Referenced context]
        - Thread: "Fix login" (id: t1, branch: fix/login)
        - Pull Request #42: "Add refs" (https://github.com/o/r/pull/42, branch: feat/refs)
        - Project: "morph" (path: /ws/morph)
        - Referenced model: gpt-5

        Review this
        """)
    }

    func testInlinedLeavesPromptAloneWithoutReferencesAndStandsAloneWithoutPrompt() {
        XCTAssertEqual(CodeContextReference.inlined([], into: "Hello"), "Hello")
        XCTAssertEqual(
            CodeContextReference.inlined([CodeContextReference(kind: "issue", id: "i1", label: "x")], into: "Hello"),
            "Hello"
        )
        XCTAssertEqual(
            CodeContextReference.inlined([CodeContextReference(kind: .pr, id: "7", label: "")], into: "  "),
            "[Referenced context]\n- Pull Request #7"
        )
    }

    // MARK: Decoding

    func testCodeMessageDecodesWithAndWithoutReferences() throws {
        let withRefs = #"""
        {"id":"m1","threadId":"t1","role":"user","content":"Look at these","createdAt":"2026-12-11T00:00:00Z",
         "references":[
           {"kind":"pr","id":"42","label":"Add refs","url":"https://github.com/o/r/pull/42","number":42,"branch":"feat/refs"},
           {"kind":"project","id":"p1","label":"morph","workspacePath":"/ws/morph"}
         ]}
        """#
        let message = try JSONDecoder().decode(CodeMessage.self, from: Data(withRefs.utf8))
        XCTAssertEqual(message.contextReferences.map(\.key), ["pr:42", "project:p1"])
        XCTAssertEqual(message.contextReferences.first?.number, 42)
        XCTAssertEqual(message.contextReferences.last?.workspacePath, "/ws/morph")

        let roundTrip = try JSONDecoder().decode(CodeMessage.self, from: JSONEncoder().encode(message))
        XCTAssertEqual(roundTrip, message)

        let without = #"{"id":"m2","threadId":"t1","role":"user","content":"Hi","createdAt":"2026-12-11T00:00:00Z"}"#
        let older = try JSONDecoder().decode(CodeMessage.self, from: Data(without.utf8))
        XCTAssertNil(older.references)
        XCTAssertEqual(older.contextReferences, [])
    }

    func testPullRequestListDecodes() throws {
        let json = #"""
        {"available":true,"prs":[
          {"number":42,"title":"Add refs","state":"OPEN","url":"https://github.com/o/r/pull/42","headRefName":"feat/refs","baseRefName":"main","author":"aaron","updatedAt":"2026-12-10T09:00:00Z","isDraft":false},
          {"number":41,"title":"Older","state":"MERGED","url":"https://github.com/o/r/pull/41"}
        ]}
        """#
        let list = try JSONDecoder().decode(CodeGitPRListResponse.self, from: Data(json.utf8))
        XCTAssertTrue(list.available)
        XCTAssertEqual(list.prs.map(\.id), [42, 41])
        XCTAssertEqual(list.prs.first?.headRefName, "feat/refs")
        XCTAssertEqual(list.prs.first?.isDraft, false)
        XCTAssertNil(list.prs.last?.author)

        let empty = try JSONDecoder().decode(CodeGitPRListResponse.self, from: Data("{}".utf8))
        XCTAssertEqual(empty, CodeGitPRListResponse(available: false))
    }

    // MARK: Capability

    func testTakesReferencesFollowsDaemonCapability() throws {
        XCTAssertEqual(CodeContextReference.daemonCapability, "references")

        let json = #"{"memberId":"aaron","projects":[],"threads":[],"approvals":[],"artifacts":[],"plugins":[],"accounts":[],"capabilities":["quotes","references"]}"#
        let snapshot = try JSONDecoder().decode(MorphCodeStateSnapshot.self, from: Data(json.utf8))
        XCTAssertTrue(snapshot.takesReferences)
        let older = MorphCodeStateSnapshot(memberId: "aaron", projects: [], threads: [], approvals: [], artifacts: [], plugins: [], accounts: [])
        XCTAssertFalse(older.takesReferences)

        let health = try JSONDecoder().decode(CodeDaemonHealth.self, from: Data(#"{"status":"ok","capabilities":["references"]}"#.utf8))
        XCTAssertTrue(health.takesReferences)
        let olderHealth = try JSONDecoder().decode(CodeDaemonHealth.self, from: Data(#"{"status":"ok","capabilities":["quotes"]}"#.utf8))
        XCTAssertFalse(olderHealth.takesReferences)
    }
}
