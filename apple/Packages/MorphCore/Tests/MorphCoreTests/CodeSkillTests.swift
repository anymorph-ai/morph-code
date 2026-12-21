import XCTest
@testable import MorphCore

private final class SkillStubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest, Data?) -> (Int, String))?

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "skills.morph.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var bodyData: Data?
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                data.append(buf, count: n)
            }
            stream.close()
            bodyData = data
        } else {
            bodyData = request.httpBody
        }
        let (status, json) = Self.handler?(request, bodyData) ?? (404, #"{"error":"not_found"}"#)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class CodeSkillTests: XCTestCase {
    private func makeTransport() -> URLSessionMorphTransport {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [SkillStubURLProtocol.self]
        let session = URLSession(configuration: cfg)
        return URLSessionMorphTransport(
            baseURL: URL(string: "https://skills.morph.test")!,
            token: "test-token",
            memberId: "aaron",
            session: session
        )
    }

    override func tearDown() {
        SkillStubURLProtocol.handler = nil
        super.tearDown()
    }

    func testSlugValidationAndNormalization() {
        XCTAssertTrue(CodeSkillValidation.isValidSlug("deploy-check"))
        XCTAssertTrue(CodeSkillValidation.isValidSlug("a"))
        XCTAssertTrue(CodeSkillValidation.isValidSlug("v2-release-1"))
        XCTAssertFalse(CodeSkillValidation.isValidSlug(""))
        XCTAssertFalse(CodeSkillValidation.isValidSlug("sync"))
        XCTAssertFalse(CodeSkillValidation.isValidSlug("team"))
        XCTAssertFalse(CodeSkillValidation.isValidSlug("-leading"))
        XCTAssertFalse(CodeSkillValidation.isValidSlug("UPPER"))
        XCTAssertFalse(CodeSkillValidation.isValidSlug("has_underscore"))
        XCTAssertFalse(CodeSkillValidation.isValidSlug("has space"))
        XCTAssertFalse(CodeSkillValidation.isValidSlug("../escape"))
        XCTAssertFalse(CodeSkillValidation.isValidSlug(String(repeating: "a", count: 65)))

        XCTAssertEqual(CodeSkillValidation.normalizeSlug("Deploy_Check  v2!"), "deploy-check-v2")
        XCTAssertEqual(CodeSkillValidation.normalizeSlug("---My.Skill---"), "my-skill")
    }

    func testSkillItemDecodesLegacyAndExtendedPayloads() throws {
        let legacyJSON = #"{"name":"alpha","description":"Legacy","source":"global","path":"/tmp/alpha/SKILL.md"}"#
        let legacy = try JSONDecoder().decode(CodeSkillItem.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacy.effectiveSlug, "alpha")
        XCTAssertEqual(legacy.effectiveScope, "local")
        XCTAssertFalse(legacy.isEditable)

        let accountJSON = #"{"slug":"deploy-check","name":"deploy-check","description":"Check","source":"global","scope":"account","editable":true,"path":"/var/lib/morphcode/state/members/aaron/skills/deploy-check/SKILL.md","updatedAt":"2026-12-16T00:00:00Z","body":"Run checks"}"#
        let account = try JSONDecoder().decode(CodeSkillItem.self, from: Data(accountJSON.utf8))
        XCTAssertEqual(account.effectiveSlug, "deploy-check")
        XCTAssertEqual(account.effectiveScope, "account")
        XCTAssertTrue(account.isEditable)
        XCTAssertEqual(account.body, "Run checks")
    }

    func testTransportSkillCRUDEndpoints() async throws {
        let transport = makeTransport()
        var recorded: [(method: String, url: String, body: String)] = []

        SkillStubURLProtocol.handler = { req, body in
            let method = req.httpMethod ?? "GET"
            let url = req.url?.absoluteString ?? ""
            let bodyStr = body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            recorded.append((method, url, bodyStr))

            if method == "GET", req.url?.path == "/v1/code/skills" {
                return (200, #"{"skills":[{"slug":"deploy-check","name":"deploy-check","description":"Check","source":"global","scope":"account","editable":true,"path":"/p/SKILL.md","body":"Step 1"}]}"#)
            }
            if method == "GET", req.url?.path == "/v1/code/skills/deploy-check" {
                return (200, #"{"skill":{"slug":"deploy-check","name":"deploy-check","description":"Check","source":"global","scope":"account","editable":true,"path":"/p/SKILL.md","body":"Step 1"}}"#)
            }
            if method == "PUT", req.url?.path == "/v1/code/skills/deploy-check" {
                return (200, #"{"skill":{"slug":"deploy-check","name":"deploy-check","description":"Updated","source":"global","scope":"account","editable":true,"path":"/p/SKILL.md","body":"Step 2"}}"#)
            }
            if method == "PUT", req.url?.path == "/v1/code/skills/sync" {
                return (200, #"{"synced":1,"skills":[{"slug":"deploy-check","name":"deploy-check","description":"Updated","source":"global","scope":"account","editable":true,"path":"/p/SKILL.md"}]}"#)
            }
            if method == "DELETE", req.url?.path == "/v1/code/skills/deploy-check" {
                return (200, #"{"deleted":true,"slug":"deploy-check"}"#)
            }
            return (404, #"{"error":"not_found"}"#)
        }

        let list = try await transport.fetchCodeSkills(projectId: nil, scope: "account", includeBody: true)
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].body, "Step 1")
        XCTAssertTrue(recorded[0].url.contains("scope=account"))
        XCTAssertTrue(recorded[0].url.contains("includeBody=1"))

        let detail = try await transport.fetchCodeSkill(slug: "deploy-check", allowReadOnly: false, projectId: nil)
        XCTAssertEqual(detail.body, "Step 1")

        let saved = try await transport.saveCodeSkill(slug: "deploy-check", description: "Updated", body: "Step 2", content: nil)
        XCTAssertEqual(saved.description, "Updated")
        XCTAssertEqual(recorded[2].method, "PUT")
        XCTAssertTrue(recorded[2].body.contains("Step 2"))

        let synced = try await transport.syncCodeAccountSkills([
            CodeSkillSyncEntry(slug: "deploy-check", description: "Updated", body: "Step 2")
        ])
        XCTAssertEqual(synced.count, 1)
        XCTAssertEqual(recorded[3].method, "PUT")
        XCTAssertTrue(recorded[3].url.hasSuffix("/v1/code/skills/sync"))

        try await transport.deleteCodeSkill(slug: "deploy-check")
        XCTAssertEqual(recorded[4].method, "DELETE")
    }

    func testResolveCopySlugHandlesCollisionsSuffixesAndLengthLimits() {
        XCTAssertEqual(
            CodeSkillValidation.resolveCopySlug(
                baseSlug: "pr-review",
                ownerMemberId: "aaron",
                existingSlugs: ["deploy-check"]
            ),
            "pr-review"
        )
        XCTAssertEqual(
            CodeSkillValidation.resolveCopySlug(
                baseSlug: "pr-review",
                ownerMemberId: "aaron",
                existingSlugs: ["pr-review"]
            ),
            "pr-review-aaron"
        )
        XCTAssertEqual(
            CodeSkillValidation.resolveCopySlug(
                baseSlug: "pr-review",
                ownerMemberId: "aaron",
                existingSlugs: ["pr-review", "pr-review-aaron"]
            ),
            "pr-review-aaron-2"
        )
        XCTAssertEqual(
            CodeSkillValidation.resolveCopySlug(
                baseSlug: "pr-review",
                ownerMemberId: "aaron",
                existingSlugs: ["pr-review", "pr-review-aaron", "pr-review-aaron-2"]
            ),
            "pr-review-aaron-3"
        )
        XCTAssertEqual(
            CodeSkillValidation.resolveCopySlug(
                baseSlug: "team",
                ownerMemberId: "bob",
                existingSlugs: []
            ),
            "team-bob"
        )

        let longBase = String(repeating: "a", count: 62)
        let resolvedLong = CodeSkillValidation.resolveCopySlug(
            baseSlug: longBase,
            ownerMemberId: "seongyun",
            existingSlugs: [longBase]
        )
        XCTAssertLessThanOrEqual(resolvedLong.count, 64)
        XCTAssertTrue(resolvedLong.hasSuffix("-seongyun"))
        XCTAssertTrue(CodeSkillValidation.isValidSlug(resolvedLong))
    }

    func testTransportTeamSkillsAndSharingEndpoints() async throws {
        let transport = makeTransport()
        var recorded: [(method: String, url: String, body: String)] = []

        SkillStubURLProtocol.handler = { req, body in
            let method = req.httpMethod ?? "GET"
            let url = req.url?.absoluteString ?? ""
            let bodyStr = body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            recorded.append((method, url, bodyStr))

            if method == "PUT", req.url?.path == "/v1/code/skills/pr-review" {
                return (200, #"{"skill":{"slug":"pr-review","name":"pr-review","description":"PR check","source":"global","scope":"account","editable":true,"shared":true,"autoInvoke":true,"path":"/p/SKILL.md","body":"Step 1"}}"#)
            }
            if method == "PATCH", req.url?.path == "/v1/code/skills/pr-review" {
                if bodyStr.contains("autoInvoke") {
                    return (200, #"{"skill":{"slug":"pr-review","name":"pr-review","description":"PR check","source":"global","scope":"account","editable":true,"shared":false,"autoInvoke":false,"path":"/p/SKILL.md","body":"Step 1"}}"#)
                }
                return (200, #"{"skill":{"slug":"pr-review","name":"pr-review","description":"PR check","source":"global","scope":"account","editable":true,"shared":false,"autoInvoke":true,"path":"/p/SKILL.md","body":"Step 1"}}"#)
            }
            if method == "GET", req.url?.path == "/v1/code/skills/team" {
                return (200, #"{"skills":[{"slug":"deploy-check","name":"deploy-check","description":"Rollout checks","ownerMemberId":"bob","ownerName":"Bob Kim","ownerAvatarUrl":"https://img.example/bob.png","updatedAt":"2026-12-16T09:00:00Z"}]}"#)
            }
            if method == "GET", req.url?.path == "/v1/code/skills/team/bob/deploy-check" {
                return (200, #"{"skill":{"slug":"deploy-check","name":"deploy-check","description":"Rollout checks","ownerMemberId":"bob","ownerName":"Bob Kim","ownerAvatarUrl":"https://img.example/bob.png","updatedAt":"2026-12-16T09:00:00Z","body":"1. Run tests\n2. Ship"}}"#)
            }
            return (404, #"{"error":"not_found"}"#)
        }

        let savedShared = try await transport.saveCodeSkill(
            slug: "pr-review",
            description: "PR check",
            body: "Step 1",
            content: nil,
            shared: true,
            autoInvoke: true
        )
        XCTAssertTrue(savedShared.isShared)
        XCTAssertTrue(savedShared.isAutoInvokeEnabled)
        XCTAssertTrue(recorded[0].body.contains(#""shared":true"#))
        XCTAssertTrue(recorded[0].body.contains(#""autoInvoke":true"#))

        let unshared = try await transport.setCodeSkillShared(slug: "pr-review", shared: false)
        XCTAssertFalse(unshared.isShared)
        XCTAssertTrue(unshared.isAutoInvokeEnabled)
        XCTAssertEqual(recorded[1].method, "PATCH")
        XCTAssertTrue(recorded[1].body.contains(#""shared":false"#))

        let manualOnly = try await transport.setCodeSkillAutoInvoke(slug: "pr-review", autoInvoke: false)
        XCTAssertFalse(manualOnly.isAutoInvokeEnabled)
        XCTAssertEqual(recorded[2].method, "PATCH")
        XCTAssertTrue(recorded[2].body.contains(#""autoInvoke":false"#))
    }

    func testSkillBrowserFilteringSelectionAndNavigation() {
        let accountSkills = [
            CodeSkillItem(
                slug: "deploy-check",
                name: "deploy-check",
                description: "Pre-release checklist",
                source: "global",
                scope: "account",
                editable: true,
                shared: true,
                autoInvoke: false,
                path: "/p/deploy-check/SKILL.md",
                body: "Run smoke tests before rollout"
            ),
            CodeSkillItem(
                slug: "sql-audit",
                name: "sql-audit",
                description: "Inspect slow queries",
                source: "global",
                scope: "account",
                editable: true,
                shared: false,
                autoInvoke: true,
                path: "/p/sql-audit/SKILL.md",
                body: "Check EXPLAIN ANALYZE output"
            ),
        ]
        // Filtering account skills matches slug, description, and body
        XCTAssertEqual(CodeSkillBrowser.filterAccountSkills(accountSkills, query: "").count, 2)
        XCTAssertEqual(CodeSkillBrowser.filterAccountSkills(accountSkills, query: "EXPLAIN").map(\.effectiveSlug), ["sql-audit"])
        XCTAssertEqual(CodeSkillBrowser.filterAccountSkills(accountSkills, query: "deploy").map(\.effectiveSlug), ["deploy-check"])

        // Selection reconciliation preserves valid selections & newSkill, falls back cleanly
        XCTAssertEqual(
            CodeSkillBrowser.reconcileSelection(nil, accountSkills: accountSkills),
            .account(slug: "deploy-check")
        )
        XCTAssertEqual(
            CodeSkillBrowser.reconcileSelection(.newSkill, accountSkills: accountSkills),
            .newSkill
        )
        XCTAssertNil(CodeSkillBrowser.reconcileSelection(.account(slug: "missing"), accountSkills: []))

        // Stepping across account skills list
        let step1 = CodeSkillBrowser.stepSelection(from: .account(slug: "deploy-check"), delta: 1, accountSkills: accountSkills)
        XCTAssertEqual(step1, .account(slug: "sql-audit"))
        // Clamped at end
        XCTAssertEqual(
            CodeSkillBrowser.stepSelection(from: step1, delta: 1, accountSkills: accountSkills),
            .account(slug: "sql-audit")
        )
        // Reverse
        XCTAssertEqual(
            CodeSkillBrowser.stepSelection(from: step1, delta: -1, accountSkills: accountSkills),
            .account(slug: "deploy-check")
        )
        // Starting from nil or newSkill
        XCTAssertEqual(
            CodeSkillBrowser.stepSelection(from: .newSkill, delta: 1, accountSkills: accountSkills),
            .account(slug: "deploy-check")
        )
        XCTAssertEqual(
            CodeSkillBrowser.stepSelection(from: nil, delta: -1, accountSkills: accountSkills),
            .account(slug: "sql-audit")
        )

        // Selection after deleting an account skill picks adjacent sibling or nil
        XCTAssertEqual(
            CodeSkillBrowser.nextSelectionAfterDelete(
                remainingAccountSkills: [accountSkills[1]],
                previousIndex: 0
            ),
            .account(slug: "sql-audit")
        )
        XCTAssertEqual(
            CodeSkillBrowser.nextSelectionAfterDelete(
                remainingAccountSkills: [accountSkills[0]],
                previousIndex: 1
            ),
            .account(slug: "deploy-check")
        )
        XCTAssertNil(
            CodeSkillBrowser.nextSelectionAfterDelete(
                remainingAccountSkills: [],
                previousIndex: 0
            )
        )
    }

    func testSkillEditorDraftDirtyAndValidationState() {
        var newDraft = CodeSkillEditorDraft.new()
        XCTAssertFalse(newDraft.hasUnsavedChanges)
        XCTAssertFalse(newDraft.canSave)

        newDraft.slug = "deploy-check"
        XCTAssertTrue(newDraft.hasUnsavedChanges)
        XCTAssertFalse(newDraft.canSave)
        XCTAssertTrue(newDraft.willOverwriteExisting(in: ["deploy-check"]))

        newDraft.body = "Run checks"
        XCTAssertTrue(newDraft.canSave)

        var existing = CodeSkillEditorDraft.editing(
            slug: "sql-audit",
            description: "Inspect slow queries",
            body: "Check EXPLAIN",
            shared: false,
            autoInvoke: true
        )
        XCTAssertFalse(existing.hasUnsavedChanges)
        XCTAssertTrue(existing.canSave)
        XCTAssertFalse(existing.willOverwriteExisting(in: ["sql-audit"]))

        existing.body = "Check EXPLAIN ANALYZE"
        XCTAssertTrue(existing.hasUnsavedChanges)
        existing.body = "Check EXPLAIN"
        XCTAssertFalse(existing.hasUnsavedChanges)

        existing.shared = true
        XCTAssertTrue(existing.hasUnsavedChanges)
    }
}
