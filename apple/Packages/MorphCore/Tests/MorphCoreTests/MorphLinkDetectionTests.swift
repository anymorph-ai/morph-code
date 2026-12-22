import XCTest
@testable import MorphCore

final class MorphLinkDetectionTests: XCTestCase {
    func testDetectsSingleURLInPlainCodeBlock() {
        let url = MorphLinkDetection.standaloneWebURL(
            inCodeBlock: "https://pr-16102-dashboard-spa-dev.team-752.workers.dev/w/heroku/site-audit/overview?preview=mock4\n",
            language: nil
        )
        XCTAssertEqual(url?.host(), "pr-16102-dashboard-spa-dev.team-752.workers.dev")
        XCTAssertEqual(url?.query(), "preview=mock4")
    }

    func testAcceptsPlainTextLanguages() {
        for language in ["", "text", "txt", "url", "plaintext", "TEXT"] {
            XCTAssertNotNil(
                MorphLinkDetection.standaloneWebURL(inCodeBlock: "  http://localhost:3000/a  ", language: language),
                language
            )
        }
    }

    func testRejectsCodeLanguagesAndCommands() {
        XCTAssertNil(MorphLinkDetection.standaloneWebURL(inCodeBlock: "https://example.com", language: "bash"))
        XCTAssertNil(MorphLinkDetection.standaloneWebURL(inCodeBlock: "curl https://example.com", language: nil))
        XCTAssertNil(MorphLinkDetection.standaloneWebURL(inCodeBlock: "https://a.com\nhttps://b.com", language: nil))
        XCTAssertNil(MorphLinkDetection.standaloneWebURL(inCodeBlock: "ftp://example.com/file", language: nil))
        XCTAssertNil(MorphLinkDetection.standaloneWebURL(inCodeBlock: "https://", language: nil))
        XCTAssertNil(MorphLinkDetection.standaloneWebURL(inCodeBlock: "", language: nil))
    }

    func testWebURLCheck() {
        XCTAssertTrue(MorphLinkDetection.isWebURL(URL(string: "https://example.com/x")!))
        XCTAssertTrue(MorphLinkDetection.isWebURL(URL(string: "HTTP://example.com")!))
        XCTAssertFalse(MorphLinkDetection.isWebURL(URL(string: "mailto:a@b.com")!))
        XCTAssertFalse(MorphLinkDetection.isWebURL(URL(fileURLWithPath: "/tmp/a.png")))
    }

    func testDisplayTitleAndSubtitle() {
        let pr = URL(string: "https://github.com/anymorph-ai/morph/pull/475")!
        XCTAssertEqual(MorphLinkDetection.displayTitle(pr), "github.com")
        XCTAssertEqual(MorphLinkDetection.displaySubtitle(pr), "/anymorph-ai/morph/pull/475")

        let preview = URL(string: "https://pr-16102-dashboard-spa-dev.team-752.workers.dev/w/heroku/site-audit/overview?preview=mock4")!
        XCTAssertEqual(MorphLinkDetection.displayTitle(preview), "pr-16102-dashboard-spa-dev.team-752.workers.dev")
        XCTAssertEqual(MorphLinkDetection.displaySubtitle(preview), "/w/heroku/site-audit/overview?preview=mock4")

        let www = URL(string: "https://www.example.com/")!
        XCTAssertEqual(MorphLinkDetection.displayTitle(www), "example.com")
        XCTAssertEqual(MorphLinkDetection.displaySubtitle(www), "https://www.example.com/")

        let local = URL(string: "http://localhost:3000/#/a")!
        XCTAssertEqual(MorphLinkDetection.displayTitle(local), "localhost:3000")
        XCTAssertEqual(MorphLinkDetection.displaySubtitle(local), "/#/a")
    }
}
