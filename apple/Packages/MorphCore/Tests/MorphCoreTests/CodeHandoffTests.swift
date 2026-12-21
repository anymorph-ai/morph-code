import Foundation
import XCTest
@testable import MorphCore

final class CodeHandoffTests: XCTestCase {
    func testParsesBothNewThreadHosts() throws {
        let a = try XCTUnwrap(MorphNewThreadDeepLink.parse(URL(string: "morph://new?project=p1&model=gpt-5&effort=high&envMode=local&prompt=hello")!))
        XCTAssertEqual(a.project, "p1")
        XCTAssertEqual(a.model, "gpt-5")
        XCTAssertEqual(a.effort, "high")
        XCTAssertEqual(a.envMode, "local")
        XCTAssertEqual(a.prompt, "hello")

        let b = try XCTUnwrap(MorphNewThreadDeepLink.parse(URL(string: "morph://code/new?path=%2Ftmp%2Frepo&title=Fix")!))
        XCTAssertEqual(b.path, "/tmp/repo")
        XCTAssertEqual(b.title, "Fix")
    }

    func testIgnoresAutoExecutionParameters() throws {
        let link = try XCTUnwrap(MorphNewThreadDeepLink.parse(
            URL(string: "morph://new?prompt=rm&autoSend=true&autoStart=1&exec=run")!
        ))
        XCTAssertEqual(link, MorphNewThreadDeepLink(
            project: nil, path: nil, title: nil, model: nil, effort: nil, envMode: nil, branch: nil, prompt: "rm"
        ))
        let rebuilt = try XCTUnwrap(link.buildURL()?.absoluteString)
        XCTAssertFalse(rebuilt.contains("autoSend"))
        XCTAssertFalse(rebuilt.contains("exec"))
    }

    func testEnforcesLengthCaps() throws {
        let long = String(repeating: "a", count: MorphNewThreadDeepLink.maxShortFieldLength + 50)
        var c = URLComponents(string: "morph://new")!
        c.queryItems = [URLQueryItem(name: "title", value: long)]
        let link = try XCTUnwrap(MorphNewThreadDeepLink.parse(c.url!))
        XCTAssertLessThanOrEqual(link.title?.count ?? 0, MorphNewThreadDeepLink.maxShortFieldLength)
    }

    func testRejectsUnrelatedURLs() {
        XCTAssertNil(MorphNewThreadDeepLink.parse(URL(string: "morph://code/thread/123")!))
        XCTAssertNil(MorphNewThreadDeepLink.parse(URL(string: "https://example.com/new?prompt=x")!))
    }

    func testBuildURLRoundTripsAndFitsKoreanPrompt() throws {
        let link = MorphNewThreadDeepLink(
            project: "p1", path: "/tmp/repo", title: "인계", model: "gpt-5", effort: "high",
            envMode: "cloud", branch: "main", prompt: "작업 내용 요약"
        )
        let url = try XCTUnwrap(link.buildURL())
        XCTAssertEqual(MorphNewThreadDeepLink.parse(url), link)

        let big = MorphNewThreadDeepLink(
            project: "p1", path: nil, title: nil, model: nil, effort: nil, envMode: nil, branch: nil,
            prompt: String(repeating: "한글 인계 요약 ", count: 400)
        )
        let bigURL = try XCTUnwrap(big.buildURL())
        XCTAssertLessThanOrEqual(bigURL.absoluteString.utf8.count, MorphNewThreadDeepLink.maxURLBytes)
        let parsed = try XCTUnwrap(MorphNewThreadDeepLink.parse(bigURL))
        XCTAssertEqual(parsed.project, "p1")
        XCTAssertFalse(parsed.prompt?.isEmpty ?? true)
    }

    func testPortableHandoffDecodesGoWireKeys() throws {
        let json = """
        {"version":1,"sourceThreadId":"t1","sourceTitle":"Fix login","sourceProjectId":"p1",
         "sourceProjectName":"morph","sourceModel":"gpt-5","sourceBranch":"main","goalText":"ship",
         "goalStatus":"active","note":"n","changedFiles":["a.swift"],
         "recentMessages":[{"role":"user","text":"hi","createdAt":"2026-01-01T00:00:00Z"}],
         "summaryMarkdown":"# Handoff","deepLinkUrl":"morph://new?prompt=x","createdAt":"2026-01-01T00:00:00Z"}
        """
        let h = try JSONDecoder().decode(CodePortableHandoff.self, from: Data(json.utf8))
        XCTAssertEqual(h.sourceThreadId, "t1")
        XCTAssertEqual(h.sourceProjectName, "morph")
        XCTAssertEqual(h.changedFiles, ["a.swift"])
        XCTAssertEqual(h.recentMessages.first?.role, "user")
        XCTAssertEqual(h.summaryMarkdown, "# Handoff")
        XCTAssertEqual(h.deepLinkUrl, "morph://new?prompt=x")

        let envelope = try JSONDecoder().decode(
            CodeThreadHandoffEnvelope.self,
            from: Data(#"{"handoff":{"sourceTitle":"x","summaryMarkdown":"s"}}"#.utf8)
        )
        XCTAssertEqual(envelope.handoff.version, 1)
        XCTAssertEqual(envelope.handoff.deepLinkUrl, "")
    }

    func testCreateFromHandoffResponseDecodesPrefillPrompt() throws {
        let missingThread = #"{"prefillPrompt":"Review this"}"#
        XCTAssertThrowsError(try JSONDecoder().decode(CodeCreateFromHandoffResponse.self, from: Data(missingThread.utf8)))
    }
}
