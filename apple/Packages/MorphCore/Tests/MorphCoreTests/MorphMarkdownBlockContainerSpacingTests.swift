import XCTest
@testable import MorphCore

final class MorphMarkdownBlockContainerSpacingTests: XCTestCase {
    /// A boxed block (a code block, which also draws a single link as a link card, a table, a quote or pictures) keeps
    /// clear room under a bold lead line or a heading instead of hugging it like the lead's own body text.
    func testBoxedBlocksKeepRoomUnderLeadLinesAndHeadings() {
        let lead = MorphMarkdownLayout.BlockKind.paragraph(isStandaloneEmphasis: true)
        for box in [MorphMarkdownLayout.BlockKind.code, .table, .quote, .images, .math] {
            XCTAssertEqual(MorphMarkdownLayout.topSpacing(previous: lead, current: box), 10, "\(box)")
            XCTAssertEqual(MorphMarkdownLayout.topSpacing(previous: .heading(2), current: box), 10, "\(box)")
            XCTAssertEqual(MorphMarkdownLayout.topSpacing(previous: .heading(4), current: box), 10, "\(box)")
        }
    }

    func testLeadLinesStillHugTheirBodyText() {
        let lead = MorphMarkdownLayout.BlockKind.paragraph(isStandaloneEmphasis: true)
        XCTAssertEqual(MorphMarkdownLayout.topSpacing(previous: lead, current: .paragraph(isStandaloneEmphasis: false)), 5)
        XCTAssertEqual(MorphMarkdownLayout.topSpacing(previous: lead, current: .bullet), 6)
        XCTAssertEqual(MorphMarkdownLayout.topSpacing(previous: .heading(2), current: .paragraph(isStandaloneEmphasis: false)), 7)
        XCTAssertEqual(MorphMarkdownLayout.topSpacing(previous: .heading(4), current: .bullet), 6)
    }

    func testBlockContainerKinds() {
        XCTAssertTrue(MorphMarkdownLayout.BlockKind.code.isBlockContainer)
        XCTAssertTrue(MorphMarkdownLayout.BlockKind.table.isBlockContainer)
        XCTAssertTrue(MorphMarkdownLayout.BlockKind.quote.isBlockContainer)
        XCTAssertTrue(MorphMarkdownLayout.BlockKind.images.isBlockContainer)
        XCTAssertTrue(MorphMarkdownLayout.BlockKind.math.isBlockContainer)
        XCTAssertFalse(MorphMarkdownLayout.BlockKind.paragraph(isStandaloneEmphasis: false).isBlockContainer)
        XCTAssertFalse(MorphMarkdownLayout.BlockKind.bullet.isBlockContainer)
        XCTAssertFalse(MorphMarkdownLayout.BlockKind.rule.isBlockContainer)
    }
}
