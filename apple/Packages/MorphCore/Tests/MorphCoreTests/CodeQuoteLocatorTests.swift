import XCTest
@testable import MorphCore

final class CodeQuoteLocatorTests: XCTestCase {
    private func makeMessage(
        id: String = "cmsg-1",
        content: String,
        blocks: [CodeTurnBlock]? = nil
    ) -> CodeMessage {
        CodeMessage(
            id: id,
            threadId: "t1",
            role: "assistant",
            content: content,
            blocks: blocks,
            createdAt: "2026-12-14T00:00:00Z"
        )
    }

    private func storageString(for markdown: String, segmentId: Int, quoteScope: [Int] = []) -> String? {
        func search(_ md: String, scope: [Int]) -> String? {
            let blocks = MorphMarkdownDocument.parse(md, skipDuplicateTitle: nil, preserveLineBreaks: false)
            let segments = MorphMarkdownDocument.selectableSegments(blocks, preserveLineBreaks: false)
            for seg in segments {
                switch seg.content {
                case .text(let proseBlocks):
                    if scope == quoteScope && seg.id == segmentId {
                        return CodeThreadFind.buildProseStorageMirror(blocks: proseBlocks, preserveLineBreaks: false).storageString
                    }
                case .block(let block):
                    if case .quote(let bid, let text) = block,
                       let nested = search(text, scope: scope + [bid]) {
                        return nested
                    }
                }
            }
            return nil
        }
        return search(markdown, scope: [])
    }

    private func slice(_ string: String, range: Range<Int>) -> String {
        let utf16 = string.utf16
        let start = utf16.index(utf16.startIndex, offsetBy: range.lowerBound)
        let end = utf16.index(utf16.startIndex, offsetBy: range.upperBound)
        return String(utf16[start..<end]) ?? ""
    }

    func testLocatesFormattedInlineMarkdownPassageWithoutHints() throws {
        let md = """
        ### 1. Summary

        macOS에서는 **정확한** `MorphAppKitScroll`이 [링크](https://example.com) 위치로 이동합니다.
        """
        let msg = makeMessage(content: md)
        let quote = CodeQuote(
            text: "**정확한** `MorphAppKitScroll`이 [링크](https://example.com) 위치로",
            sourceMessageId: msg.id,
            sourceKind: CodeQuote.SourceKind.answer
        )

        let loc = try XCTUnwrap(CodeQuoteLocator.locate(quote: quote, in: msg))
        XCTAssertEqual(loc.container, .answer)
        XCTAssertEqual(loc.segmentId, 0)

        let storage = try XCTUnwrap(storageString(for: md, segmentId: loc.segmentId))
        XCTAssertEqual(slice(storage, range: loc.utf16Range), "정확한 MorphAppKitScroll이 링크 위치로")
    }

    func testLocatesMultiLineListAndBlockquotePassage() throws {
        let md = """
        Intro line.

        - First **item** here
        - Second `item` here

        > Quoted line one
        """
        let msg = makeMessage(content: md)
        let quote = CodeQuote(
            text: "- First **item** here\n- Second `item` here",
            sourceMessageId: msg.id,
            sourceKind: CodeQuote.SourceKind.answer
        )

        let loc = try XCTUnwrap(CodeQuoteLocator.locate(quote: quote, in: msg))
        let storage = try XCTUnwrap(storageString(for: md, segmentId: loc.segmentId))
        XCTAssertEqual(slice(storage, range: loc.utf16Range), "First item here\n•\tSecond item here")
    }

    func testLocatesSecondSegmentAfterCodeBlock() throws {
        let md = """
        Before code.

        ```swift
        let x = 1
        ```

        After code target phrase here.
        """
        let msg = makeMessage(content: md)
        let quote = CodeQuote(
            text: "target phrase",
            sourceMessageId: msg.id,
            sourceKind: CodeQuote.SourceKind.answer
        )

        let loc = try XCTUnwrap(CodeQuoteLocator.locate(quote: quote, in: msg))
        XCTAssertGreaterThan(loc.segmentId, 0)
        let storage = try XCTUnwrap(storageString(for: md, segmentId: loc.segmentId))
        XCTAssertEqual(slice(storage, range: loc.utf16Range), "target phrase")
    }

    func testHonorsRangeHintToDisambiguateDuplicateOccurrences() throws {
        let md = """
        Step 1: confirm deploy.

        Step 2: confirm deploy.

        Step 3: confirm deploy.
        """
        let msg = makeMessage(content: md)
        let storage = try XCTUnwrap(storageString(for: md, segmentId: 0))
        let ns = storage as NSString
        let first = ns.range(of: "confirm deploy")
        let second = ns.range(of: "confirm deploy", range: NSRange(location: NSMaxRange(first), length: ns.length - NSMaxRange(first)))
        let third = ns.range(of: "confirm deploy", range: NSRange(location: NSMaxRange(second), length: ns.length - NSMaxRange(second)))
        XCTAssertNotEqual(third.location, NSNotFound)

        let quote = CodeQuote(
            text: "confirm deploy",
            sourceMessageId: msg.id,
            sourceKind: CodeQuote.SourceKind.answer,
            sourceSegmentId: 0,
            sourceUtf16Start: third.location,
            sourceUtf16Length: third.length
        )

        let loc = try XCTUnwrap(CodeQuoteLocator.locate(quote: quote, in: msg))
        XCTAssertEqual(loc.utf16Range, third.location..<(third.location + third.length))
        XCTAssertEqual(slice(storage, range: loc.utf16Range), "confirm deploy")
    }

    func testFallsBackToTextMatchingWhenHintIsStaleOrOutOfBounds() throws {
        let md = "Alpha beta gamma delta."
        let msg = makeMessage(content: md)
        let quote = CodeQuote(
            text: "gamma delta",
            sourceMessageId: msg.id,
            sourceKind: CodeQuote.SourceKind.answer,
            sourceSegmentId: 0,
            sourceUtf16Start: 0,
            sourceUtf16Length: 5 // points at "Alpha", not "gamma delta"
        )

        let loc = try XCTUnwrap(CodeQuoteLocator.locate(quote: quote, in: msg))
        let storage = try XCTUnwrap(storageString(for: md, segmentId: loc.segmentId))
        XCTAssertEqual(slice(storage, range: loc.utf16Range), "gamma delta")
    }

    func testLocatesQuoteInsideNoteBlockInWorkLog() throws {
        let noteBlock = CodeTurnBlock(
            id: "blk-note-2",
            kind: "text",
            content: "  Checked `MorphDesign.swift` and found the bridge.  ",
            status: "ok"
        )
        let stepBlock = CodeTurnBlock(
            id: "blk-step-1",
            kind: "tool_call",
            title: "Read MorphDesign.swift",
            status: "ok"
        )
        let msg = makeMessage(
            content: "Final answer text.",
            blocks: [stepBlock, noteBlock]
        )
        let quote = CodeQuote(
            text: "found the bridge",
            sourceMessageId: msg.id,
            sourceKind: CodeQuote.SourceKind.note,
            sourceBlockId: "blk-note-2"
        )

        let loc = try XCTUnwrap(CodeQuoteLocator.locate(quote: quote, in: msg))
        XCTAssertEqual(loc.container, .note(blockId: "blk-note-2"))
        let trimmedNote = try XCTUnwrap(noteBlock.content).trimmingCharacters(in: .whitespacesAndNewlines)
        let storage = try XCTUnwrap(storageString(for: trimmedNote, segmentId: loc.segmentId))
        XCTAssertEqual(slice(storage, range: loc.utf16Range), "found the bridge")
    }

    func testLocatesTruncatedEllipsisQuoteByPrefix() throws {
        let md = "This is a very long quoted sentence that continues well beyond the truncation marker in the stored quote."
        let msg = makeMessage(content: md)
        let quote = CodeQuote(
            text: "This is a very long quoted sentence…",
            sourceMessageId: msg.id,
            sourceKind: CodeQuote.SourceKind.answer
        )

        let loc = try XCTUnwrap(CodeQuoteLocator.locate(quote: quote, in: msg))
        let storage = try XCTUnwrap(storageString(for: md, segmentId: loc.segmentId))
        XCTAssertEqual(slice(storage, range: loc.utf16Range), "This is a very long quoted sentence")
    }

    func testLocatesPassageInsideNonProseBlockquoteScope() throws {
        let md = """
        > ```swift
        > let a = 1
        > ```
        >
        > Nested quoted prose target.
        """
        let msg = makeMessage(content: md)
        let quote = CodeQuote(
            text: "> Nested quoted prose target.",
            sourceMessageId: msg.id,
            sourceKind: CodeQuote.SourceKind.answer
        )

        let loc = try XCTUnwrap(CodeQuoteLocator.locate(quote: quote, in: msg))
        XCTAssertFalse(loc.quoteScope.isEmpty)
        let storage = try XCTUnwrap(storageString(for: md, segmentId: loc.segmentId, quoteScope: loc.quoteScope))
        XCTAssertEqual(slice(storage, range: loc.utf16Range), "Nested quoted prose target.")
    }
}
