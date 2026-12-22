import Foundation
import XCTest
@testable import MorphCore

/// A line holding only a bare address and no other Markdown punctuation must still go through inline parsing,
/// or the address renders as plain text that cannot be clicked.
final class MorphBareLinkDetectionTests: XCTestCase {
    func testBareAddressesNeedInlineParsing() {
        XCTAssertTrue(MorphMarkdownDocument.containsInlineMarkdownSyntax(
            "T19-A IRP 계좌 개설과 수수료: https://01a12a8f-bebb-72ed-8b53-9cac2daebe1f.anymorph.app/irp-account-opening-and-fees"
        ))
        XCTAssertTrue(MorphMarkdownDocument.containsInlineMarkdownSyntax("see http://example.com"))
        XCTAssertTrue(MorphMarkdownDocument.containsInlineMarkdownSyntax("see www.example.com/x"))
        XCTAssertTrue(MorphMarkdownDocument.containsInlineMarkdownSyntax("mail alice@example.com"))
    }

    func testPlainTextStaysOnFastPath() {
        XCTAssertFalse(MorphMarkdownDocument.containsInlineMarkdownSyntax("v2.3이 반영된 미리보기 7건 링크입니다."))
        XCTAssertFalse(MorphMarkdownDocument.containsInlineMarkdownSyntax("ratio 3:1 and path a/b"))
    }

    func testBareAddressParsesIntoLink() throws {
        let raw = "T21-A 앱 환전: https://example.anymorph.app/bank-app-currency-exchange-pickup-guide"
        let parsed = try XCTUnwrap(MorphMarkdownLayout.parseInlineAttributedString(raw))
        let links = parsed.runs.compactMap(\.link)
        XCTAssertEqual(links, [URL(string: "https://example.anymorph.app/bank-app-currency-exchange-pickup-guide")!])
        XCTAssertEqual(MorphMarkdownDocument.visibleInlineText(raw), raw)
    }
}
