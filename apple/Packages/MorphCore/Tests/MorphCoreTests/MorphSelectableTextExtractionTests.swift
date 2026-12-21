import Foundation
import XCTest
@testable import MorphCore

final class MorphSelectableTextExtractionTests: XCTestCase {
    func testPlainTextCopiesExactSubstringIncludingKoreanAndEmoji() {
        let storage = NSAttributedString(string: "안녕하세요 👋 Morph iOS 복사 테스트")
        let full = storage.string as NSString
        let range = full.range(of: "👋 Morph iOS")
        XCTAssertEqual(
            MorphSelectableTextExtraction.plainText(in: range, of: storage),
            "👋 Morph iOS"
        )
    }

    func testPlainTextReplacesDrawnMarkersSoftBreaksAndRules() {
        let storage = NSMutableAttributedString()
        storage.append(NSAttributedString(string: "•\t", attributes: [.morphCopyText: "- "]))
        storage.append(NSAttributedString(string: "첫째 줄\u{2028}둘째 줄\n"))
        storage.append(NSAttributedString(string: "\u{FFFC}\t", attributes: [.morphCopyText: "  - [x] "]))
        storage.append(NSAttributedString(string: "완료 항목\n"))
        storage.append(NSAttributedString(string: "1.\t", attributes: [.morphCopyText: "1. "]))
        storage.append(NSAttributedString(string: "번호 항목\n"))
        storage.append(NSAttributedString(string: "\u{200B}", attributes: [.morphCopyText: "---"]))

        let whole = NSRange(location: 0, length: storage.length)
        XCTAssertEqual(
            MorphSelectableTextExtraction.plainText(in: whole, of: storage),
            "- 첫째 줄\n둘째 줄\n  - [x] 완료 항목\n1. 번호 항목\n---"
        )
    }

    func testPlainTextClampsOutOfBoundsAndEmptyRanges() {
        let storage = NSAttributedString(string: "hello world")
        XCTAssertEqual(MorphSelectableTextExtraction.plainText(in: NSRange(location: NSNotFound, length: 0), of: storage), "")
        XCTAssertEqual(MorphSelectableTextExtraction.plainText(in: NSRange(location: 6, length: 50), of: storage), "world")
        XCTAssertEqual(MorphSelectableTextExtraction.plainText(in: NSRange(location: 99, length: 5), of: storage), "")
        XCTAssertEqual(MorphSelectableTextExtraction.plainText(in: NSRange(location: 0, length: 0), of: storage), "")
    }

    func testPlainTextStripsStrayPlaceholderCharactersOutsideCopyTextRuns() {
        let storage = NSAttributedString(string: "alpha\u{200B}beta\u{FFFC}gamma")
        let whole = NSRange(location: 0, length: storage.length)
        XCTAssertEqual(MorphSelectableTextExtraction.plainText(in: whole, of: storage), "alphabetagamma")
    }

    func testPlainTextJoinsMultipleDisjointRangesWithNewline() {
        let storage = NSAttributedString(string: "alpha beta gamma")
        let ranges = [NSRange(location: 0, length: 5), NSRange(location: 11, length: 5)]
        XCTAssertEqual(MorphSelectableTextExtraction.plainText(in: ranges, of: storage), "alpha\ngamma")
    }

    func testSearchTextExcludesDrawnMarkersAndRules() {
        let storage = NSMutableAttributedString()
        storage.append(NSAttributedString(string: "•\t", attributes: [.morphCopyText: "- "]))
        storage.append(NSAttributedString(string: "항목 내용\u{2028}다음 줄"))

        let whole = NSRange(location: 0, length: storage.length)
        XCTAssertEqual(MorphSelectableTextExtraction.searchText(in: [whole], of: storage), "항목 내용\n다음 줄")
    }

    func testMarkdownTextReconstructsHeadingsQuotesListsAndInlineStyles() {
        let storage = NSMutableAttributedString()
        storage.append(NSAttributedString(
            string: "제목",
            attributes: [.morphHeadingLevel: 2]
        ))
        storage.append(NSAttributedString(string: "\n"))
        storage.append(NSAttributedString(
            string: "•\t",
            attributes: [.morphCopyText: "- ", .morphQuoteDepth: 1]
        ))
        storage.append(NSAttributedString(
            string: "중요 ",
            attributes: [.morphInlineMarkdown: "b", .morphQuoteDepth: 1]
        ))
        storage.append(NSAttributedString(
            string: "foo.swift",
            attributes: [
                .morphInlineMarkdown: "c",
                .morphQuoteDepth: 1,
                .morphLink: URL(string: "morph-file://open?path=foo.swift&line=12")!,
            ]
        ))
        storage.append(NSAttributedString(
            string: " ",
            attributes: [.morphQuoteDepth: 1]
        ))
        storage.append(NSAttributedString(
            string: "문서",
            attributes: [
                .morphQuoteDepth: 1,
                .morphLink: URL(string: "https://example.com")!,
            ]
        ))

        let whole = NSRange(location: 0, length: storage.length)
        XCTAssertEqual(
            MorphSelectableTextExtraction.markdownText(in: whole, of: storage),
            "## 제목\n> - **중요** `foo.swift` [문서](https://example.com)"
        )
    }

    func testMarkdownTextHandlesBacktickInsideInlineCodeAndFormattingEdgeCases() {
        let storage = NSMutableAttributedString()
        storage.append(NSAttributedString(string: "a`b", attributes: [.morphInlineMarkdown: "c"]))
        storage.append(NSAttributedString(string: " "))
        storage.append(NSAttributedString(string: "strike", attributes: [.morphInlineMarkdown: "bis"]))

        let whole = NSRange(location: 0, length: storage.length)
        XCTAssertEqual(
            MorphSelectableTextExtraction.markdownText(in: whole, of: storage),
            "`` a`b `` ***~~strike~~***"
        )
    }

    func testClampedUTF16RangeHandlesBounds() {
        XCTAssertEqual(MorphSelectableTextExtraction.clampedUTF16Range(2..<6, length: 10), NSRange(location: 2, length: 4))
        XCTAssertEqual(MorphSelectableTextExtraction.clampedUTF16Range(-3..<20, length: 10), NSRange(location: 0, length: 10))
        XCTAssertNil(MorphSelectableTextExtraction.clampedUTF16Range(10..<12, length: 10))
        XCTAssertNil(MorphSelectableTextExtraction.clampedUTF16Range(4..<4, length: 10))
        XCTAssertNil(MorphSelectableTextExtraction.clampedUTF16Range(0..<3, length: 0))
    }
}
