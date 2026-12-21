import XCTest
@testable import MorphCore

final class CodeThreadFindTests: XCTestCase {
    private func makeMessage(
        id: String,
        role: String,
        content: String,
        blocks: [CodeTurnBlock]? = nil,
        compaction: CodeCompactionMeta? = nil
    ) -> CodeMessage {
        CodeMessage(
            id: id,
            threadId: "t-1",
            role: role,
            content: content,
            blocks: blocks,
            compaction: compaction,
            createdAt: "2026-12-12T00:00:00Z"
        )
    }

    func testNormalizeSelectionForFindHandlesWhitespaceMultilineAndLengthCap() {
        XCTAssertNil(CodeThreadFind.normalizeSelectionForFind(""))
        XCTAssertNil(CodeThreadFind.normalizeSelectionForFind("   \n\t  "))
        XCTAssertEqual(CodeThreadFind.normalizeSelectionForFind("  hello world  "), "hello world")
        XCTAssertEqual(
            CodeThreadFind.normalizeSelectionForFind("\n  첫 번째 줄\u{2028}두 번째 줄\r\n세 번째 줄"),
            "첫 번째 줄"
        )
        let longText = String(repeating: "a", count: 300)
        XCTAssertEqual(CodeThreadFind.normalizeSelectionForFind(longText)?.count, CodeThreadFind.maxSelectionQueryLength)
    }

    func testCountsMultipleOccurrencesWithinSingleResponseInReadingOrder() {
        let messages = [
            makeMessage(id: "m1", role: "user", content: "Find token here"),
            makeMessage(id: "m2", role: "assistant", content: "First token, second TOKEN, and third token."),
        ]

        let result = CodeThreadFind.search(messages: messages, query: "token")
        XCTAssertEqual(result.matches.count, 4)
        XCTAssertEqual(result.matches.map { $0.messageId }, ["m1", "m2", "m2", "m2"])
        XCTAssertEqual(result.matches.map { $0.indexInMessage }, [0, 0, 1, 2])
        XCTAssertEqual(result.matchesByMessageId["m1"]?.count, 1)
        XCTAssertEqual(result.matchesByMessageId["m2"]?.count, 3)
    }

    func testExcludesFoldedWorkLogBlocksAndCompactionMarkers() {
        let workLogBlocks = [
            CodeTurnBlock(id: "b-think", kind: "thinking", content: "secretNeedle in thinking", status: "ok"),
            CodeTurnBlock(id: "b-tool", kind: "tool_call", content: "secretNeedle in tool", status: "ok", toolName: "read_file"),
            CodeTurnBlock(id: "b-cmd", kind: "terminal", status: "ok", command: "echo secretNeedle", stdout: "secretNeedle"),
            CodeTurnBlock(id: "b-note", kind: "text", content: "secretNeedle in work note", status: "ok"),
            CodeTurnBlock(id: "b-user-shown", kind: "user_input", content: "visible mid-turn needle", status: "ok"),
            CodeTurnBlock(id: "b-user-empty", kind: "user_input", content: "   ", status: "ok"),
        ]
        let compaction = CodeCompactionMeta(
            trigger: "auto",
            native: true,
            preTokens: 10000,
            postTokens: 2000,
            summary: "secretNeedle summary"
        )
        let messages = [
            makeMessage(id: "m-compact", role: "system", content: "secretNeedle compaction", compaction: compaction),
            makeMessage(id: "m-sys", role: "system", content: "Reverted needle note"),
            makeMessage(id: "m-asst", role: "assistant", content: "Final answer needle", blocks: workLogBlocks),
        ]

        let secretResult = CodeThreadFind.search(messages: messages, query: "secretNeedle")
        XCTAssertTrue(secretResult.matches.isEmpty)

        let needleResult = CodeThreadFind.search(messages: messages, query: "needle")
        XCTAssertEqual(needleResult.matches.count, 3)
        XCTAssertEqual(needleResult.matches.map { $0.messageId }, ["m-sys", "m-asst", "m-asst"])
        if case .systemNote = needleResult.matches[0].target {} else { XCTFail("Expected systemNote") }
        if case .midTurnUserInput(let blkId, _) = needleResult.matches[1].target {
            XCTAssertEqual(blkId, "b-user-shown")
        } else {
            XCTFail("Expected visible mid-turn user input")
        }
        if case .markdownProse = needleResult.matches[2].target {} else { XCTFail("Expected markdownProse") }
    }

    func testMatchesVisibleMarkdownTextAndIgnoresHiddenLinkURLs() {
        let markdown = "Check **bold**word and [visible label](https://hidden-domain.example/secret) plus `inlineCode`."
        let boldWord = CodeThreadFind.searchMarkdown(markdown, messageId: "m1", query: "boldword")
        XCTAssertEqual(boldWord.count, 1)

        let hiddenURL = CodeThreadFind.searchMarkdown(markdown, messageId: "m1", query: "hidden-domain")
        XCTAssertTrue(hiddenURL.isEmpty)

        let label = CodeThreadFind.searchMarkdown(markdown, messageId: "m1", query: "visible label")
        XCTAssertEqual(label.count, 1)

        let inlineCode = CodeThreadFind.searchMarkdown(markdown, messageId: "m1", query: "inlineCode")
        XCTAssertEqual(inlineCode.count, 1)
    }

    func testProseStorageMirrorUTF16RangesAlignExactlyWithRenderedString() {
        let markdown = """
        # Heading target

        First paragraph with **target** and `target`.

        - Bullet item target
        - [x] Done task target
        1. Numbered target

        > Quoted target

        ---

        Final target
        """

        let blocks = MorphMarkdownDocument.parse(markdown)
        let segments = MorphMarkdownDocument.selectableSegments(blocks, preserveLineBreaks: false)
        XCTAssertEqual(segments.count, 1)
        guard case .text(let proseBlocks) = segments[0].content else {
            return XCTFail("Expected single prose segment")
        }
        let mirror = CodeThreadFind.buildProseStorageMirror(blocks: proseBlocks)
        let nsMirror = mirror.storageString as NSString

        let matches = CodeThreadFind.searchMarkdown(markdown, messageId: "m1", query: "target")
        XCTAssertEqual(matches.count, 8)
        for match in matches {
            guard case .markdownProse(_, _, _, _, let segRange, _) = match.target else {
                return XCTFail("Expected markdownProse")
            }
            let slice = nsMirror.substring(with: NSRange(location: segRange.lowerBound, length: segRange.count))
            XCTAssertEqual(slice, "target")
        }
    }

    func testCodeBlockMatchesTrackExactOneBasedLineAndSkipsClosedMermaid() {
        let markdown = """
        Intro text.

        ```swift
        let alpha = 1
        let beta = alpha + alpha
        ```

        ```mermaid
        graph TD
          alpha --> beta
        ```
        """

        let matches = CodeThreadFind.searchMarkdown(markdown, messageId: "m1", query: "alpha")
        XCTAssertEqual(matches.count, 3)

        if case .markdownCode(_, _, let line1, let range1, _) = matches[0].target {
            XCTAssertEqual(line1, 1)
            XCTAssertEqual(range1, 4..<9)
        } else {
            XCTFail("Expected code line 1 match")
        }
        if case .markdownCode(_, _, let line2, let range2, _) = matches[1].target {
            XCTAssertEqual(line2, 2)
            XCTAssertEqual(range2, 11..<16)
        } else {
            XCTFail("Expected code line 2 first match")
        }
        if case .markdownCode(_, _, let line3, let range3, _) = matches[2].target {
            XCTAssertEqual(line3, 2)
            XCTAssertEqual(range3, 19..<24)
        } else {
            XCTFail("Expected code line 2 second match")
        }
    }

    func testTableHeaderAndBodyMatchesAndNonOverlappingRepeats() {
        let markdown = """
        | Name | Status |
        | --- | --- |
        | **Alpha** | aaaa |
        """

        let headerMatches = CodeThreadFind.searchMarkdown(markdown, messageId: "m1", query: "status")
        XCTAssertEqual(headerMatches.count, 1)
        if case .markdownTableCell(_, _, let row, let col, _, let range) = headerMatches[0].target {
            XCTAssertEqual(row, -1)
            XCTAssertEqual(col, 1)
            XCTAssertEqual(range, 0..<6)
        } else {
            XCTFail("Expected header match")
        }

        let repeatMatches = CodeThreadFind.searchMarkdown(markdown, messageId: "m1", query: "aa")
        XCTAssertEqual(repeatMatches.count, 2)
        if case .markdownTableCell(_, _, let row, let col, _, let r1) = repeatMatches[0].target,
           case .markdownTableCell(_, _, _, _, _, let r2) = repeatMatches[1].target {
            XCTAssertEqual(row, 0)
            XCTAssertEqual(col, 1)
            XCTAssertEqual(r1, 0..<2)
            XCTAssertEqual(r2, 2..<4)
        } else {
            XCTFail("Expected non-overlapping cell matches")
        }
    }

    func testNonProseBlockquoteKeepsDistinctQuoteScope() {
        let markdown = """
        ```swift
        let x = 1
        ```

        > ```swift
        > let x = 2
        > ```
        """
        let matches = CodeThreadFind.searchMarkdown(markdown, messageId: "m1", query: "let x")
        XCTAssertEqual(matches.count, 2)
        if case .markdownCode(let scope0, _, _, _, _) = matches[0].target,
           case .markdownCode(let scope1, _, _, _, _) = matches[1].target {
            XCTAssertEqual(scope0, [])
            XCTAssertEqual(scope1, [1])
        } else {
            XCTFail("Expected two code matches in distinct quote scopes")
        }
    }

    func testInitialMatchIndexLocksOntoSelectedProseRangeOrFallsBackToLatest() {
        let messages = [
            makeMessage(id: "m1", role: "assistant", content: "foo first\n\nfoo second\n\nfoo third"),
        ]
        let result = CodeThreadFind.search(messages: messages, query: "foo")
        XCTAssertEqual(result.matches.count, 3)

        XCTAssertEqual(CodeThreadFind.initialMatchIndex(in: result.matches), 2)

        guard case .markdownProse(_, let segId, _, _, let midRange, _) = result.matches[1].target else {
            return XCTFail("Expected prose match")
        }
        let selection = CodeThreadFindSelection(
            text: "foo",
            sourceMessageId: "m1",
            sourceSegmentId: segId,
            sourceUTF16Range: midRange
        )
        XCTAssertEqual(CodeThreadFind.initialMatchIndex(in: result.matches, preferredSelection: selection), 1)
    }

    func testStepMatchIndexWrapsBothDirections() {
        XCTAssertEqual(CodeThreadFind.stepMatchIndex(current: 0, count: 3, delta: -1), 2)
        XCTAssertEqual(CodeThreadFind.stepMatchIndex(current: 2, count: 3, delta: 1), 0)
        XCTAssertEqual(CodeThreadFind.stepMatchIndex(current: 1, count: 3, delta: 1), 2)
        XCTAssertEqual(CodeThreadFind.stepMatchIndex(current: 0, count: 0, delta: 1), 0)
    }

    func testCodeBlockRangesAlignWithNewlineJoinedCodeText() {
        let code = "let alpha = 1\n\nlet alpha2 = alpha"
        let messages = [
            makeMessage(id: "m1", role: "assistant", content: "```swift\n\(code)\n```"),
        ]
        let result = CodeThreadFind.search(messages: messages, query: "alpha")
        XCTAssertEqual(result.matches.count, 3)
        let state = result.stateForMessage("m1", activeMatch: result.matches[1], focusToken: 1)
        let ranges = state?.codeBlockRanges(blockId: 0) ?? []
        XCTAssertEqual(ranges.count, 3)
        XCTAssertEqual(ranges.map(\.isActive), [false, true, false])
        let ns = code as NSString
        for item in ranges {
            let nsRange = NSRange(location: item.range.lowerBound, length: item.range.count)
            XCTAssertEqual(ns.substring(with: nsRange), "alpha")
        }
        XCTAssertEqual(result.matches[0].codeBlockAnchorId, CodeThreadFindAnchor.markdownBlock(messageId: "m1", blockId: 0))
    }
}
