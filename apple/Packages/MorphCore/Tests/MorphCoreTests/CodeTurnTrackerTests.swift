import XCTest
@testable import MorphCore

final class CodeTurnTrackerTests: XCTestCase {

    // MARK: - Turn Extraction

    func testExtractsUserAssistantTurnsAndSkipsSystemMessages() {
        let messages: [CodeMessage] = [
            makeMessage(id: "u1", role: "user", content: "First question"),
            makeMessage(id: "a1", role: "assistant", content: "First **answer** with details."),
            makeMessage(id: "s1", role: "system", content: "Context compacted"),
            makeMessage(id: "u2", role: "user", content: "Second question\nwith newline"),
            makeMessage(id: "a2", role: "assistant", content: "Second answer."),
        ]

        let entries = CodeTurnTracker.entries(from: messages)
        XCTAssertEqual(entries.count, 2)

        XCTAssertEqual(entries[0].id, "u1")
        XCTAssertEqual(entries[0].userMessageId, "u1")
        XCTAssertEqual(entries[0].replyMessageId, "a1")
        XCTAssertEqual(entries[0].turnIndex, 0)
        XCTAssertEqual(entries[0].promptTitle, "First question")
        XCTAssertEqual(entries[0].replyPreview, "First **answer** with details.")
        XCTAssertFalse(entries[0].isLive)

        XCTAssertEqual(entries[1].id, "u2")
        XCTAssertEqual(entries[1].replyMessageId, "a2")
        XCTAssertEqual(entries[1].turnIndex, 1)
        XCTAssertEqual(entries[1].promptTitle, "Second question with newline")
        XCTAssertEqual(entries[1].replyPreview, "Second answer.")
    }

    func testFallbackPromptTitleForImageOnlyOrQuotedUserMessage() {
        let imageBlock = CodeTurnBlock(id: "img1", kind: "image", title: "screen.png")
        let quoteBlock = CodeTurnBlock(id: "q1", kind: "quote", content: "quoted snippet here")
        let messages: [CodeMessage] = [
            makeMessage(id: "u-img", role: "user", content: "   ", blocks: [imageBlock]),
            makeMessage(id: "u-quote", role: "user", content: "", blocks: [quoteBlock]),
        ]

        let entries = CodeTurnTracker.entries(from: messages, imageFallback: "Image attachment")
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].promptTitle, "Image attachment")
        XCTAssertEqual(entries[1].promptTitle, "quoted snippet here")
    }

    func testAssistantReplyFallsBackToTextBlocksWhenContentEmpty() {
        let textBlock = CodeTurnBlock(id: "b1", kind: "text", content: "Block reply text")
        let toolBlock = CodeTurnBlock(id: "b2", kind: "tool_call", toolName: "read_file")
        let messages: [CodeMessage] = [
            makeMessage(id: "u1", role: "user", content: "Check files"),
            makeMessage(id: "a1", role: "assistant", content: "   ", blocks: [toolBlock, textBlock]),
        ]

        let entries = CodeTurnTracker.entries(from: messages)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].replyPreview, "Block reply text")
    }

    func testHidingMessageIdReplacedByLiveTurn() {
        let messages: [CodeMessage] = [
            makeMessage(id: "u1", role: "user", content: "Earlier prompt"),
            makeMessage(id: "a1", role: "assistant", content: "Earlier reply"),
            makeMessage(id: "u2", role: "user", content: "In-flight prompt"),
        ]
        let live = CodeTurnTrackerLiveTurn(
            anchorId: "pending-abc",
            prompt: "In-flight prompt",
            imageCount: 0,
            quoteText: nil,
            replyText: "Streaming partial reply"
        )

        let entries = CodeTurnTracker.entries(
            from: messages,
            hidingMessageId: "u2",
            liveTurn: live,
            isRunning: true
        )
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[1].id, "pending-abc")
        XCTAssertEqual(entries[1].userMessageId, "pending-abc")
        XCTAssertEqual(entries[1].promptTitle, "In-flight prompt")
        XCTAssertEqual(entries[1].replyPreview, "Streaming partial reply")
        XCTAssertTrue(entries[1].isLive)
    }

    func testMarksTrailingUnansweredTurnLiveWhenRunningWithoutPendingPrompt() {
        let messages: [CodeMessage] = [
            makeMessage(id: "u1", role: "user", content: "Remote turn"),
        ]

        let entries = CodeTurnTracker.entries(from: messages, isRunning: true)
        XCTAssertEqual(entries.count, 1)
        XCTAssertTrue(entries[0].isLive)
        XCTAssertNil(entries[0].replyPreview)
    }

    // MARK: - Preview Formatting

    func testFormatReplyPreviewStripsBlockMarkdownAndPreservesInlineBold() {
        let markdown = """
        ## Summary

        한 줄로 줄이면 사이트 문제가 아니라 **질문한 타이밍** 문제.

        ```swift
        let hidden = 123
        ```

        - 10-26에 [OpenAI](https://openai.com) 쪽에서 몇 시간 동안 특별한 동작이 켜져 있었음.
        """

        let preview = CodeTurnTracker.formatReplyPreview(markdown)
        XCTAssertEqual(
            preview,
            "Summary\n\n한 줄로 줄이면 사이트 문제가 아니라 **질문한 타이밍** 문제.\n\n10-26에 OpenAI 쪽에서 몇 시간 동안 특별한 동작이 켜져 있었음."
        )
    }

    func testFormatReplyPreviewTruncatesWithoutUnbalancedBoldDelimiters() {
        let markdown = "Intro text followed by **a very long bold phrase that definitely gets cut right in the middle** of the sentence."
        let preview = CodeTurnTracker.formatReplyPreview(markdown, maxCharacters: 45)
        XCTAssertNotNil(preview)
        let unwrapped = preview!
        XCTAssertTrue(unwrapped.hasSuffix("…"))
        // Must have an even number of "**" markers so inline markdown never breaks.
        let boldMarkerCount = unwrapped.components(separatedBy: "**").count - 1
        XCTAssertEqual(boldMarkerCount % 2, 0, "Unbalanced bold markers in: \(unwrapped)")
    }

    func testFormatReplyPreviewHandlesCodeOnlyReply() {
        let markdown = """
        ```bash
        swift test
        ```
        """
        XCTAssertEqual(CodeTurnTracker.formatReplyPreview(markdown), "`swift test`")
    }

    // MARK: - Fisheye Wave Geometry

    func testTickWidthPeaksAtHoverAndTapersSymmetrically() {
        let center = CodeTurnTracker.tickWidth(index: 5, hoverPosition: 5.0)
        let near1 = CodeTurnTracker.tickWidth(index: 4, hoverPosition: 5.0)
        let near1Mirror = CodeTurnTracker.tickWidth(index: 6, hoverPosition: 5.0)
        let near2 = CodeTurnTracker.tickWidth(index: 3, hoverPosition: 5.0)
        let far = CodeTurnTracker.tickWidth(index: 0, hoverPosition: 5.0)
        let idle = CodeTurnTracker.tickWidth(index: 5, hoverPosition: nil)

        XCTAssertEqual(center, 26.0, accuracy: 0.001)
        XCTAssertEqual(near1, near1Mirror, accuracy: 0.001)
        XCTAssertGreaterThan(center, near1)
        XCTAssertGreaterThan(near1, near2)
        XCTAssertGreaterThan(near2, far)
        XCTAssertEqual(far, 10.0, accuracy: 0.001)
        XCTAssertEqual(idle, 10.0, accuracy: 0.001)
    }

    func testHoveredIndexClampsToValidBounds() {
        let top = CodeTurnTracker.hoveredIndex(pointerY: -20, topPadding: 8, pitch: 10, itemCount: 5)
        XCTAssertEqual(top?.index, 0)
        XCTAssertEqual(top?.continuousPosition ?? -1, 0, accuracy: 0.001)

        let mid = CodeTurnTracker.hoveredIndex(pointerY: 33, topPadding: 8, pitch: 10, itemCount: 5)
        XCTAssertEqual(mid?.index, 2)
        XCTAssertEqual(mid?.continuousPosition ?? -1, 2.0, accuracy: 0.001)

        let bottom = CodeTurnTracker.hoveredIndex(pointerY: 500, topPadding: 8, pitch: 10, itemCount: 5)
        XCTAssertEqual(bottom?.index, 4)
        XCTAssertEqual(bottom?.continuousPosition ?? -1, 4.0, accuracy: 0.001)

        XCTAssertNil(CodeTurnTracker.hoveredIndex(pointerY: 10, topPadding: 8, pitch: 10, itemCount: 0))
    }

    // MARK: - Visible Turn Detection

    func testVisibleTurnIndicesHighlightsMultipleSpansInViewport() {
        let spans = [
            CodeTurnSpan(turnIndex: 0, minY: 0, maxY: 300),
            CodeTurnSpan(turnIndex: 1, minY: 300, maxY: 600),
            CodeTurnSpan(turnIndex: 2, minY: 600, maxY: 900),
            CodeTurnSpan(turnIndex: 3, minY: 900, maxY: 1200),
        ]

        // Viewport covers turn 2 and turn 3 (like the bottom two active ticks).
        let visible = CodeTurnTracker.visibleTurnIndices(
            spans: spans,
            viewportMinY: 650,
            viewportMaxY: 1200
        )
        XCTAssertEqual(visible, [2, 3])
    }

    func testVisibleTurnIndicesStaysOnSingleLongTurn() {
        let spans = [
            CodeTurnSpan(turnIndex: 0, minY: 0, maxY: 200),
            CodeTurnSpan(turnIndex: 1, minY: 200, maxY: 2400),
            CodeTurnSpan(turnIndex: 2, minY: 2400, maxY: 2700),
        ]

        let visible = CodeTurnTracker.visibleTurnIndices(
            spans: spans,
            viewportMinY: 900,
            viewportMaxY: 1500
        )
        XCTAssertEqual(visible, [1])
    }

    func testVisibleTurnIndicesFallsBackToNearestSpanOutsideBounds() {
        let spans = [
            CodeTurnSpan(turnIndex: 2, minY: 400, maxY: 700),
            CodeTurnSpan(turnIndex: 3, minY: 700, maxY: 1000),
        ]

        let above = CodeTurnTracker.visibleTurnIndices(spans: spans, viewportMinY: 0, viewportMaxY: 200)
        XCTAssertEqual(above, [2])

        let below = CodeTurnTracker.visibleTurnIndices(spans: spans, viewportMinY: 1200, viewportMaxY: 1600)
        XCTAssertEqual(below, [3])
    }

    // MARK: - Rail Layout & Popover Clamping

    func testLayoutHidesWhenPaneTooNarrowAndCompressesForManyTurns() {
        XCTAssertNil(CodeTurnTracker.layout(itemCount: 5, paneWidth: 480, availableHeight: 700))
        XCTAssertNil(CodeTurnTracker.layout(itemCount: 0, paneWidth: 960, availableHeight: 700))

        let wide = CodeTurnTracker.layout(itemCount: 10, paneWidth: 960, availableHeight: 700)
        XCTAssertEqual(wide?.pitch, 10.0)
        XCTAssertEqual(wide?.railLeadingInset, 14.0)
        XCTAssertEqual(wide?.requiresInternalScroll, false)

        let tight = CodeTurnTracker.layout(itemCount: 10, paneWidth: 700, availableHeight: 700)
        XCTAssertEqual(tight?.railLeadingInset, 8.0)

        let compressed = CodeTurnTracker.layout(itemCount: 65, paneWidth: 960, availableHeight: 700)
        XCTAssertNotNil(compressed)
        XCTAssertLessThan(compressed!.pitch, 10.0)
        XCTAssertGreaterThanOrEqual(compressed!.pitch, 5.0)
        XCTAssertEqual(compressed?.requiresInternalScroll, false)

        let overflow = CodeTurnTracker.layout(itemCount: 140, paneWidth: 960, availableHeight: 700)
        XCTAssertEqual(overflow?.pitch, 5.0)
        XCTAssertEqual(overflow?.requiresInternalScroll, true)
    }

    func testPopoverOriginYClampsWithinSafeBounds() {
        let clampedTop = CodeTurnTracker.popoverOriginY(
            tickCenterY: 20,
            cardHeight: 120,
            containerHeight: 700,
            topInset: 56,
            bottomInset: 16
        )
        XCTAssertEqual(clampedTop, 56, accuracy: 0.001)

        let clampedBottom = CodeTurnTracker.popoverOriginY(
            tickCenterY: 680,
            cardHeight: 120,
            containerHeight: 700,
            topInset: 56,
            bottomInset: 16
        )
        XCTAssertEqual(clampedBottom, 564, accuracy: 0.001)

        let middle = CodeTurnTracker.popoverOriginY(
            tickCenterY: 320,
            cardHeight: 120,
            containerHeight: 700,
            topInset: 56,
            bottomInset: 16
        )
        XCTAssertGreaterThan(middle, 56)
        XCTAssertLessThan(middle, 564)
    }

    // MARK: - Helpers

    private func makeMessage(
        id: String,
        role: String,
        content: String,
        blocks: [CodeTurnBlock]? = nil
    ) -> CodeMessage {
        CodeMessage(
            id: id,
            threadId: "t1",
            role: role,
            content: content,
            blocks: blocks,
            createdAt: "2026-12-15T12:00:00Z"
        )
    }
}
