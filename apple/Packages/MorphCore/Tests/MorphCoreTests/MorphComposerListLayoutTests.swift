import XCTest
@testable import MorphCore

final class MorphComposerListLayoutTests: XCTestCase {
    private func items(_ text: String) -> [MorphComposerListLayout.Item] {
        MorphComposerListLayout.items(in: text, range: NSRange(location: 0, length: (text as NSString).length))
    }

    private func summary(_ text: String) -> [String] {
        let ns = text as NSString
        return items(text).map { item in
            let kind = item.marker == .bullet ? "bullet" : "number"
            let task = item.task.map { " task:" + ns.substring(with: $0) } ?? ""
            return "\(kind) \(item.depth) \(ns.substring(with: item.markerRange))\(task)"
        }
    }

    func testBulletsAndNumbersWithTheirDepths() {
        XCTAssertEqual(summary("- a\n- b"), ["bullet 0 -", "bullet 0 -"])
        XCTAssertEqual(summary("1. a\n   1. b\n2. c"), ["number 0 1.", "number 1 1.", "number 0 2."])
        XCTAssertEqual(summary("- a\n  - b\n    - c\n* d\n+ e"), ["bullet 0 -", "bullet 1 -", "bullet 2 -", "bullet 0 *", "bullet 0 +"])
        XCTAssertEqual(summary("10. a\n3) b"), ["number 0 10.", "number 0 3)"])
    }

    func testRangesOnTheLine() {
        let text = "x\n  - [ ] task"
        let item = items(text)[0]
        XCTAssertEqual(item.line, NSRange(location: 2, length: 12))
        XCTAssertEqual(item.indent, NSRange(location: 2, length: 2))
        XCTAssertEqual(item.markerRange, NSRange(location: 4, length: 1))
        XCTAssertEqual(item.space, NSRange(location: 5, length: 1))
        XCTAssertEqual(item.task, NSRange(location: 6, length: 4))
        XCTAssertEqual(summary("- [x] done"), ["bullet 0 - task:[x] "])
    }

    func testAnEmptyItemIsStillAnItem() {
        XCTAssertEqual(summary("- "), ["bullet 0 -"])
        XCTAssertEqual(summary("1. "), ["number 0 1."])
    }

    func testOnlyOneSpaceAfterTheMarkerMakesAnItem() {
        // Pasted diffs and code keep their dashes: "-    return x" is a removed line, not a list.
        XCTAssertEqual(summary("-  a\n-\ta\n-a\n1.a\n--- b"), [])
        XCTAssertEqual(summary("\t- a"), [])
    }

    func testFencedCodeHasNoItems() {
        XCTAssertEqual(summary("```\n- a\n```\n- b"), ["bullet 0 -"])
        XCTAssertEqual(summary("~~~yaml\n- a\n~~~\n1. b"), ["number 0 1."])
        let text = "```\n- a\n- b"
        let inside = MorphComposerListLayout.items(in: text, range: NSRange(location: 4, length: 7))
        XCTAssertEqual(inside, [])
    }

    func testFenceStateCarriesFromFarAbove() {
        let text = "intro\n```\nline\n\n- in code\n```\n\n- out"
        let ns = text as NSString
        let inCode = ns.range(of: "- in code")
        XCTAssertEqual(MorphComposerListLayout.items(in: text, range: ns.lineRange(for: inCode)), [])
        let out = ns.range(of: "- out")
        XCTAssertEqual(MorphComposerListLayout.items(in: text, range: ns.lineRange(for: out)).count, 1)
        // A ``` in the middle of a line, or a tilde fence closed by backticks, does not count.
        let inline = "say ```x``` here\n- a"
        XCTAssertEqual(MorphComposerListLayout.items(in: inline, range: (inline as NSString).range(of: "- a")).count, 1)
        let mixed = "~~~\n```\n- a"
        XCTAssertEqual(MorphComposerListLayout.items(in: mixed, range: (mixed as NSString).range(of: "- a")), [])
    }

    func testFenceLines() {
        XCTAssertTrue(MorphComposerListLayout.containsFenceLine("```"))
        XCTAssertTrue(MorphComposerListLayout.containsFenceLine("a\n   ~~~yaml"))
        XCTAssertFalse(MorphComposerListLayout.containsFenceLine("say `x` and ``y``"))
        XCTAssertFalse(MorphComposerListLayout.containsFenceLine("say ```x```"))
        XCTAssertFalse(MorphComposerListLayout.containsFenceLine("    ```"))
    }

    func testInlineCodeDoesNotRestyleToTheEnd() {
        let text = "- use `x` here\nplain\nmore"
        let range = MorphComposerListLayout.restyleRange(in: text, edited: NSRange(location: 3, length: 1), fenceMayHaveChanged: false)
        XCTAssertEqual((text as NSString).substring(with: range), "- use `x` here\n")
    }

    func testAParagraphEndsTheNesting() {
        XCTAssertEqual(summary("- a\nfoo\n  - b"), ["bullet 0 -", "bullet 0 -"])
        XCTAssertEqual(summary("- a\n  more\n  - b"), ["bullet 0 -", "bullet 1 -"])
        XCTAssertEqual(summary("- a\n\n  - b"), ["bullet 0 -", "bullet 0 -"])
    }

    func testRestyleRangeCoversTheWholeList() {
        let text = "intro\n\n- a\n- b\n  - c\n\nend"
        let ns = text as NSString
        let edited = NSRange(location: ns.range(of: "b").location, length: 1)
        let range = MorphComposerListLayout.restyleRange(in: text, edited: edited, fenceMayHaveChanged: false)
        XCTAssertEqual(ns.substring(with: range), "- a\n- b\n  - c\n")
    }

    func testRestyleRangeOfAPlainLineIsThatLine() {
        let text = "one\ntwo\nthree"
        let ns = text as NSString
        let range = MorphComposerListLayout.restyleRange(in: text, edited: NSRange(location: 5, length: 0), fenceMayHaveChanged: false)
        XCTAssertEqual(ns.substring(with: range), "two\n")
    }

    func testRestyleRangeRunsToTheEndWhenAFenceMayHaveChanged() {
        let text = "- a\n```\n- b\n```\n- c"
        let ns = text as NSString
        let fenceLine = ns.range(of: "```")
        let range = MorphComposerListLayout.restyleRange(in: text, edited: fenceLine, fenceMayHaveChanged: false)
        XCTAssertEqual(NSMaxRange(range), ns.length)
        XCTAssertEqual(range.location, 0)
        let plain = MorphComposerListLayout.restyleRange(in: "x\ny", edited: NSRange(location: 0, length: 0), fenceMayHaveChanged: true)
        XCTAssertEqual(plain, NSRange(location: 0, length: 3))
    }
}
