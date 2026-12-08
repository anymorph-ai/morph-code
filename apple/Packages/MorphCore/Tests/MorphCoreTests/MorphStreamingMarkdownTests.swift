import XCTest
@testable import MorphCore

final class MorphStreamingMarkdownTests: XCTestCase {
    private func stable(_ text: String) -> String {
        MorphStreamingMarkdown.stabilize(text)
    }

    func testLeavesBalancedTextAlone() {
        XCTAssertEqual(stable("**요약** 끝"), "**요약** 끝")
        XCTAssertEqual(stable("# 제목\n- 항목 `code`"), "# 제목\n- 항목 `code`")
        XCTAssertEqual(stable(""), "")
    }

    func testClosesOpenInlineMarkersOnTheLastLine() {
        XCTAssertEqual(stable("**굵은 한 줄"), "**굵은 한 줄**")
        XCTAssertEqual(stable("- **commit:** 변경을 `git ad"), "- **commit:** 변경을 `git ad`")
        XCTAssertEqual(stable("~~지운 말"), "~~지운 말~~")
        XCTAssertEqual(stable("**굵게 *기울임"), "**굵게 *기울임***")
    }

    func testOnlyTheLastLineIsTouched() {
        XCTAssertEqual(stable("a ** b\n**진행"), "a ** b\n**진행**")
    }

    func testDropsAnOpenerWithNothingAfterIt() {
        XCTAssertEqual(stable("결과는 **"), "결과는")
        XCTAssertEqual(stable("값은 `"), "값은")
    }

    func testIgnoresMarkersInsideInlineCodeAndEscapes() {
        XCTAssertEqual(stable("`a ** b`"), "`a ** b`")
        XCTAssertEqual(stable("별표 \\* 하나"), "별표 \\* 하나")
        XCTAssertEqual(stable("2 * 3 = 6"), "2 * 3 = 6")
    }

    func testBulletStarIsNotEmphasis() {
        XCTAssertEqual(stable("* 항목"), "* 항목")
        XCTAssertEqual(stable("* **항목"), "* **항목**")
    }

    func testShowsOnlyTheTextOfAnUnfinishedLink() {
        XCTAssertEqual(stable("자세한 건 [PR #12"), "자세한 건 PR #12")
        XCTAssertEqual(stable("자세한 건 [PR #12](https://git"), "자세한 건 PR #12")
        XCTAssertEqual(stable("완성 [a](b) 끝"), "완성 [a](b) 끝")
        XCTAssertEqual(stable("그림 ![chart](/tmp/a"), "그림")
    }

    func testHoldsMarkerOnlyLines() {
        XCTAssertEqual(stable("문단\n\n#"), "문단")
        XCTAssertEqual(stable("문단\n- "), "문단")
        XCTAssertEqual(stable("문단\n1."), "문단")
        XCTAssertEqual(stable("문단\n- 항목"), "문단\n- 항목")
    }

    func testHoldsATableHeaderUntilItsSeparatorArrives() {
        XCTAssertEqual(stable("표입니다.\n\n| 이름 | 값 |"), "표입니다.")
        XCTAssertEqual(stable("| 이름 | 값 |\n|---|---|"), "| 이름 | 값 |\n|---|---|")
        XCTAssertEqual(stable("| 이름 | 값 |\n|---|---|\n| a | **b"), "| 이름 | 값 |\n|---|---|\n| a | **b**")
    }

    func testLeavesAnOpenCodeFenceToTheRenderer() {
        let open = "설명\n```swift\nlet a = \"**\""
        XCTAssertEqual(stable(open), open)
    }

    func testSplitStablePrefixKeepsCompletedBlocksAndIsolatesActiveTail() {
        let single = "아직 한 문단만 스트리밍 중"
        let singleSplit = MorphStreamingMarkdown.splitStablePrefix(single)
        XCTAssertEqual(singleSplit.stable, "")
        XCTAssertEqual(singleSplit.liveTail, single)

        let multi = "# 제목\n\n첫 번째 문단 완료.\n\n두 번째 문단 **진행"
        let multiSplit = MorphStreamingMarkdown.splitStablePrefix(multi)
        XCTAssertEqual(multiSplit.stable, "# 제목\n\n첫 번째 문단 완료.")
        XCTAssertEqual(multiSplit.liveTail, "두 번째 문단 **진행")
    }

    func testSplitStablePrefixNeverSplitsInsideOpenCodeFence() {
        let openFence = "개요 문단.\n\n```swift\nlet a = 1\n\nlet b = 2"
        let split = MorphStreamingMarkdown.splitStablePrefix(openFence)
        XCTAssertEqual(split.stable, "개요 문단.")
        XCTAssertEqual(split.liveTail, "```swift\nlet a = 1\n\nlet b = 2")

        let closedThenNext = "개요 문단.\n\n```swift\nlet a = 1\n\nlet b = 2\n```\n\n마무리 문단"
        let closedSplit = MorphStreamingMarkdown.splitStablePrefix(closedThenNext)
        XCTAssertEqual(closedSplit.stable, "개요 문단.\n\n```swift\nlet a = 1\n\nlet b = 2\n```")
        XCTAssertEqual(closedSplit.liveTail, "마무리 문단")
    }
}
