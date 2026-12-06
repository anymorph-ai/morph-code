import XCTest
@testable import MorphCore

final class MorphMarkdownLayoutTests: XCTestCase {
    func testStandaloneEmphasisDetection() {
        XCTAssertTrue(MorphMarkdownLayout.isStandaloneEmphasisParagraph("**PR #125 배포 완료: main 병합**"))
        XCTAssertTrue(MorphMarkdownLayout.isStandaloneEmphasisParagraph("  **Next: TestFlight 빌드 113 확인**  "))
        XCTAssertTrue(MorphMarkdownLayout.isStandaloneEmphasisParagraph("__완료: 모든 점검 통과__"))

        // Multiple bold spans in one paragraph must NOT be treated as a single lead line.
        XCTAssertFalse(MorphMarkdownLayout.isStandaloneEmphasisParagraph("**완료:** `morphs-ovh` 정상 기동"))
        XCTAssertFalse(MorphMarkdownLayout.isStandaloneEmphasisParagraph("**앞부분** 일반 본문 **뒷부분**"))
        XCTAssertFalse(MorphMarkdownLayout.isStandaloneEmphasisParagraph("일반 문장입니다."))
        XCTAssertFalse(MorphMarkdownLayout.isStandaloneEmphasisParagraph("****"))
        XCTAssertFalse(MorphMarkdownLayout.isStandaloneEmphasisParagraph("**첫 줄\n둘째 줄**"))
    }

    func testFirstBlockHasNoTopSpacing() {
        XCTAssertEqual(MorphMarkdownLayout.topSpacing(previous: nil, current: .heading(1)), 0)
        XCTAssertEqual(MorphMarkdownLayout.topSpacing(previous: nil, current: .paragraph(isStandaloneEmphasis: true)), 0)
        XCTAssertEqual(MorphMarkdownLayout.topSpacing(previous: nil, current: .bullet), 0)
    }

    func testSpacingHierarchyDistinguishesListsParagraphsAndSections() {
        let listToList = MorphMarkdownLayout.topSpacing(previous: .bullet, current: .bullet)
        let paraToList = MorphMarkdownLayout.topSpacing(previous: .paragraph(isStandaloneEmphasis: false), current: .bullet)
        let listToPara = MorphMarkdownLayout.topSpacing(previous: .bullet, current: .paragraph(isStandaloneEmphasis: false))
        let paraToPara = MorphMarkdownLayout.topSpacing(previous: .paragraph(isStandaloneEmphasis: false), current: .paragraph(isStandaloneEmphasis: false))
        let paraToEmphasisLead = MorphMarkdownLayout.topSpacing(previous: .paragraph(isStandaloneEmphasis: false), current: .paragraph(isStandaloneEmphasis: true))
        let emphasisLeadToBody = MorphMarkdownLayout.topSpacing(previous: .paragraph(isStandaloneEmphasis: true), current: .paragraph(isStandaloneEmphasis: false))
        let paraToHeading2 = MorphMarkdownLayout.topSpacing(previous: .paragraph(isStandaloneEmphasis: false), current: .heading(2))
        let headingToBody = MorphMarkdownLayout.topSpacing(previous: .heading(2), current: .paragraph(isStandaloneEmphasis: false))

        // List items sit closer together than paragraph breaks, and section leads pull away from previous blocks
        // while staying closely attached to their own following body.
        XCTAssertLessThan(listToList, paraToList)
        XCTAssertEqual(paraToList, listToPara)
        XCTAssertEqual(paraToList, paraToPara)
        XCTAssertGreaterThan(paraToEmphasisLead, paraToPara)
        XCTAssertLessThan(emphasisLeadToBody, listToList)
        XCTAssertGreaterThan(paraToHeading2, paraToPara)
        XCTAssertLessThan(headingToBody, paraToPara)
    }

    func testEscapeSingleTildePreservesRangesAndDoubleTildeStrikethrough() {
        XCTAssertEqual(
            MorphMarkdownLayout.escapeSingleTildeStrikethrough("~70~80ms"),
            "\\~70\\~80ms"
        )
        XCTAssertEqual(
            MorphMarkdownLayout.escapeSingleTildeStrikethrough("~250ms"),
            "\\~250ms"
        )
        XCTAssertEqual(
            MorphMarkdownLayout.escapeSingleTildeStrikethrough("약 ~70~80ms (기존 ~~250ms~~)"),
            "약 \\~70\\~80ms (기존 ~~250ms~~)"
        )
        // Code spans and already-escaped tildes must stay untouched.
        XCTAssertEqual(
            MorphMarkdownLayout.escapeSingleTildeStrikethrough("`~70~80ms`와 \\~30ms"),
            "`~70~80ms`와 \\~30ms"
        )
        XCTAssertEqual(
            MorphMarkdownLayout.escapeSingleTildeStrikethrough("``~a`~b~`` vs ~1~2"),
            "``~a`~b~`` vs \\~1\\~2"
        )
    }

    func testPictureTableStacksRowsWhenItsColumnsGetTooNarrowForPictures() {
        // A before/after table keeps its columns in a Mac conversation (~720pt) and on an iPad.
        XCTAssertFalse(MorphMarkdownLayout.tableStacksRows(columnCount: 3, hasImages: true, availableWidth: 724))
        XCTAssertFalse(MorphMarkdownLayout.tableStacksRows(columnCount: 3, hasImages: true, availableWidth: 620))
        // On an iPhone (~343pt) each row becomes a card, so pictures keep the full width.
        XCTAssertTrue(MorphMarkdownLayout.tableStacksRows(columnCount: 3, hasImages: true, availableWidth: 343))
        XCTAssertTrue(MorphMarkdownLayout.tableStacksRows(columnCount: 2, hasImages: true, availableWidth: 343))
        // Text tables keep their columns and scroll sideways as before; unmeasured or one-column tables never stack.
        XCTAssertFalse(MorphMarkdownLayout.tableStacksRows(columnCount: 3, hasImages: false, availableWidth: 343))
        XCTAssertFalse(MorphMarkdownLayout.tableStacksRows(columnCount: 3, hasImages: true, availableWidth: 0))
        XCTAssertFalse(MorphMarkdownLayout.tableStacksRows(columnCount: 1, hasImages: true, availableWidth: 343))
    }

    func testTableScrollThresholdMatchesColumnCountAndAvailableWidth() {
        // 3-column table fills desktop width (~720pt) without scrolling, but scrolls on narrow mobile if needed.
        XCTAssertFalse(MorphMarkdownLayout.tableNeedsHorizontalScroll(columnCount: 3, availableWidth: 724))
        XCTAssertTrue(MorphMarkdownLayout.tableNeedsHorizontalScroll(columnCount: 3, availableWidth: 320))
        // 6-column table scrolls on desktop rather than crushing columns.
        XCTAssertTrue(MorphMarkdownLayout.tableNeedsHorizontalScroll(columnCount: 6, availableWidth: 724))
        XCTAssertFalse(MorphMarkdownLayout.tableNeedsHorizontalScroll(columnCount: 0, availableWidth: 724))
        XCTAssertFalse(MorphMarkdownLayout.tableNeedsHorizontalScroll(columnCount: 4, availableWidth: 0))
    }
}
