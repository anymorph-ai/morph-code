import Foundation
import XCTest
@testable import MorphCore

final class CodeThreadLinkTests: XCTestCase {
    private let serp = "cth-1797062789404866000-76"

    private func resolver(_ known: [String: String]) -> (String) -> CodeContextReference? {
        { id in known[id].map { CodeContextReference(kind: .thread, id: id, label: $0, title: $0) } }
    }

    // MARK: Finding links

    func testFindsThreadLinksOfBothSchemes() {
        let text = "morph://code/thread/\(serp) 지금 이거 처리 하고 있긴 한데 MORPH-DEV://Code/Thread/cth-9"
        let found = CodeThreadLink.matches(in: text)

        XCTAssertEqual(found.map(\.threadId), [serp, "cth-9"])
        XCTAssertEqual(String(text[found[0].range]), "morph://code/thread/\(serp)")
        XCTAssertEqual(String(text[found[1].range]), "MORPH-DEV://Code/Thread/cth-9")
    }

    func testLinkEndsBeforeSentencePunctuationQueryAndFragment() {
        let text = "(morph://code/thread/cth-1), morph://code/thread/cth-2. morph://code/thread/cth-3?x=1#top"
        let found = CodeThreadLink.matches(in: text)

        XCTAssertEqual(found.map(\.threadId), ["cth-1", "cth-2", "cth-3"])
        XCTAssertEqual(String(text[found[1].range]), "morph://code/thread/cth-2")
    }

    func testOtherLinksAreNotThreadLinks() {
        for text in [
            "morph://code/new?prompt=x",
            "morph://code/thread/",
            "morph://code/thread/.",
            "https://example.com/code/thread/cth-1",
            "notmorph://code/thread/cth-1",
            "plain words",
        ] {
            XCTAssertTrue(CodeThreadLink.matches(in: text).isEmpty, text)
        }
    }

    func testLinkOfThreadIsWhatCopyThreadLinkGives() {
        XCTAssertEqual(CodeThreadLink.link(threadId: serp), "morph://code/thread/\(serp)")
        XCTAssertEqual(CodeThreadLink.matches(in: CodeThreadLink.link(threadId: serp)).map(\.threadId), [serp])
    }

    // MARK: Lifting pasted links into mentions

    func testPastedLinkBecomesAMentionAndLeavesTheWords() throws {
        let pasted = "morph://code/thread/\(serp) 지금 이거 처리 하고 있긴 한데"
        let lifted = try XCTUnwrap(CodeThreadLink.lifting(from: pasted, previous: "", resolve: resolver([serp: "SERP 예열 최적화"])))

        XCTAssertEqual(lifted.text, "지금 이거 처리 하고 있긴 한데")
        XCTAssertEqual(lifted.references.map(\.key), ["thread:\(serp)"])
        XCTAssertEqual(lifted.references.first?.chipLabel, "@SERP 예열 최적화")
    }

    func testLinkInTheMiddleAndAtTheEndKeepsOneSpaceBetweenWords() throws {
        let known = resolver([serp: "SERP", "cth-2": "Other"])

        let middle = try XCTUnwrap(CodeThreadLink.lifting(from: "이거 morph://code/thread/\(serp) 봐줘", previous: "이거  봐줘", resolve: known))
        XCTAssertEqual(middle.text, "이거 봐줘")

        let end = try XCTUnwrap(CodeThreadLink.lifting(from: "이거 봐줘 morph://code/thread/\(serp)", previous: "이거 봐줘 ", resolve: known))
        XCTAssertEqual(end.text, "이거 봐줘 ", "the caret stays a space after the words, ready for more")

        let lines = try XCTUnwrap(CodeThreadLink.lifting(
            from: "첫 줄\nmorph://code/thread/\(serp)\nmorph-dev://code/thread/cth-2 둘째",
            previous: "첫 줄\n",
            resolve: known
        ))
        XCTAssertEqual(lines.text, "첫 줄\n\n둘째")
        XCTAssertEqual(lines.references.map(\.id), [serp, "cth-2"])
    }

    func testOnlyALinkLeavesAnEmptyComposer() throws {
        let lifted = try XCTUnwrap(CodeThreadLink.lifting(from: "morph://code/thread/\(serp)", previous: "", resolve: resolver([serp: "SERP"])))
        XCTAssertEqual(lifted.text, "")
        XCTAssertEqual(lifted.references.count, 1)
    }

    func testRepeatedLinkLiftsOnce() throws {
        let text = "morph://code/thread/\(serp) morph://code/thread/\(serp) 둘 다"
        let lifted = try XCTUnwrap(CodeThreadLink.lifting(from: text, previous: "", resolve: resolver([serp: "SERP"])))
        XCTAssertEqual(lifted.text, "둘 다")
        XCTAssertEqual(lifted.references.count, 1)
    }

    func testUnknownThreadStaysAsText() {
        let text = "morph://code/thread/cth-unknown 이거"
        XCTAssertNil(CodeThreadLink.lifting(from: text, previous: "", resolve: resolver([serp: "SERP"])))
    }

    func testKnownLinkLiftsWhileUnknownOneStays() throws {
        let text = "morph://code/thread/cth-unknown morph://code/thread/\(serp) 비교"
        let lifted = try XCTUnwrap(CodeThreadLink.lifting(from: text, previous: "", resolve: resolver([serp: "SERP"])))
        XCTAssertEqual(lifted.text, "morph://code/thread/cth-unknown 비교")
        XCTAssertEqual(lifted.references.map(\.id), [serp])
    }

    func testLinkInsideOtherMarkupStaysAsText() {
        let known = resolver([serp: "SERP"])
        for text in [
            "[그 작업](morph://code/thread/\(serp))",
            "<morph://code/thread/\(serp)>",
            "`morph://code/thread/\(serp)`",
            "morph://code/thread/\(serp)?x=1",
        ] {
            XCTAssertNil(CodeThreadLink.lifting(from: text, previous: "", resolve: known), text)
        }
    }

    /// A link the member already had in the text, and chose to keep as text, is not lifted by a later keystroke.
    func testLinkAlreadyInTheTextIsLeftAlone() throws {
        let known = resolver([serp: "SERP", "cth-2": "Other"])
        let kept = "morph://code/thread/\(serp) 이거"
        XCTAssertNil(CodeThreadLink.lifting(from: kept + " 봐", previous: kept, resolve: known))

        let added = try XCTUnwrap(CodeThreadLink.lifting(from: kept + " morph://code/thread/cth-2", previous: kept, resolve: known))
        XCTAssertEqual(added.text, kept + " ")
        XCTAssertEqual(added.references.map(\.id), ["cth-2"])
    }
}
