import Foundation
import XCTest
@testable import MorphCore

final class TextPerformanceTests: XCTestCase {
    func testHasNonWhitespaceContentMatchesTrimmingBehavior() {
        XCTAssertFalse("".hasNonWhitespaceContent)
        XCTAssertFalse("   \t\n\r  ".hasNonWhitespaceContent)
        XCTAssertFalse("\u{00A0}\u{2003}\u{3000}".hasNonWhitespaceContent)
        XCTAssertTrue("a".hasNonWhitespaceContent)
        XCTAssertTrue("   \n  안녕  ".hasNonWhitespaceContent)
        XCTAssertTrue(String(repeating: " ", count: 50_000) + "x" != "" && (String(repeating: " ", count: 50_000) + "x").hasNonWhitespaceContent)
    }

    func testIsByteEqualSkipsUnicodeNormalizationOnLargeKoreanStrings() {
        let base = String(repeating: "한글 긴 텍스트 성능 테스트 payload 12345\n", count: 3_500)
        let copy = base + ""
        let mutated = base + "x"
        let sameLenDiffEnd = String(base.dropLast()) + "!"

        let start = CFAbsoluteTimeGetCurrent()
        XCTAssertTrue(base.isByteEqual(to: copy))
        XCTAssertFalse(base.isByteEqual(to: mutated))
        XCTAssertFalse(base.isByteEqual(to: sameLenDiffEnd))
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertLessThan(elapsed, 0.02)
    }

    func testComposerTextMetricsHandlesLargePastesQuickly() {
        let twentyLines = (0..<20).map { "line \($0)" }.joined(separator: "\n")
        XCTAssertTrue(ComposerTextMetrics.exceedsLineCount(twentyLines, maxLines: 8))
        XCTAssertFalse(ComposerTextMetrics.exceedsLineCount("a\nb\nc", maxLines: 8))
        XCTAssertTrue(ComposerTextMetrics.nsStringExceedsLineCount(twentyLines as NSString, maxLines: 8))
        XCTAssertFalse(ComposerTextMetrics.nsStringExceedsLineCount("a\nb\nc" as NSString, maxLines: 8))

        // 200KB single-line JSON paste must produce a small bounded measurement prefix.
        let hugeSingleLine = String(repeating: "{\"key\":\"값1234567890\"},", count: 8_000)
        let prefix = ComposerTextMetrics.boundedMeasurementPrefix(
            hugeSingleLine,
            availableWidth: 360,
            maxLines: 8
        )
        XCTAssertLessThan(prefix.utf16.count, 3_000)
        XCTAssertGreaterThan(prefix.utf16.count, 500)

        let nsPrefix = ComposerTextMetrics.boundedMeasurementPrefix(
            nsString: hugeSingleLine as NSString,
            availableWidth: 360,
            maxLines: 8
        )
        XCTAssertLessThan((nsPrefix as NSString).length, 3_000)
        XCTAssertGreaterThan((nsPrefix as NSString).length, 500)

        let nsSample = "first\nsecond\nthird" as NSString
        XCTAssertFalse(ComposerTextMetrics.utf16RangeContainsNewline(nsSample, location: 0, length: 5))
        XCTAssertTrue(ComposerTextMetrics.utf16RangeContainsNewline(nsSample, location: 0, length: 6))
        XCTAssertFalse(ComposerTextMetrics.utf16RangeContainsNewline(nsSample, location: 13, length: 5))
    }

    func testSanitizedSingleLineQueryCollapsesNewlinesAndCapsLength() {
        let raw = "hello\nworld\r\n" + String(repeating: "a", count: 1_000)
        let sanitized = ComposerTextMetrics.sanitizedSingleLineQuery(raw, maxLength: 100)
        XCTAssertEqual(sanitized.count, 100)
        XCTAssertFalse(sanitized.contains("\n"))
        XCTAssertFalse(sanitized.contains("\r"))
        XCTAssertTrue(sanitized.hasPrefix("hello world a"))
    }

    func testLongTextPreviewSummarizesLargePasteWithoutFullCopy() {
        let short = "hello\nworld"
        let shortSummary = LongTextPreview.summarize(short, maxLines: 12, maxCharacters: 1_200)
        XCTAssertFalse(shortSummary.isTruncated)
        XCTAssertEqual(shortSummary.previewText, short)
        XCTAssertEqual(shortSummary.totalLines, 2)

        let manyLines = (1...2_500).map { "line \($0): some log output here" }.joined(separator: "\n")
        let start = CFAbsoluteTimeGetCurrent()
        let summary = LongTextPreview.summarize(manyLines, maxLines: 12, maxCharacters: 1_200)
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertTrue(summary.isTruncated)
        XCTAssertEqual(summary.totalLines, 2_500)
        XCTAssertLessThanOrEqual(summary.previewText.split(separator: "\n", omittingEmptySubsequences: false).count, 12)
        XCTAssertLessThan(elapsed, 0.05)
    }

    func testMorphSyntaxHighlighterLinearPerformanceOnLargeCodeAndPunctuation() {
        // Worst-case punctuation run that previously hit O(L²) string concatenation in `emit`.
        let punctuationLine = String(repeating: "()[]{};,", count: 1_500)
        let startPunct = CFAbsoluteTimeGetCurrent()
        let punctTokens = MorphSyntaxHighlighter.tokenize(punctuationLine, language: "swift")
        let punctElapsed = CFAbsoluteTimeGetCurrent() - startPunct
        XCTAssertEqual(punctTokens.count, 1)
        XCTAssertEqual(punctTokens[0].map(\.text).joined(), punctuationLine)
        XCTAssertLessThan(punctElapsed, 0.25)

        // Realistic 1,000-line Swift file must preserve multiline comments & tokenize rapidly.
        let body = (0..<1_000).map { idx in
            "    public func handleItem\(idx)(value: Int) -> String { return \"item-\\(value)\" } // note \(idx)"
        }.joined(separator: "\n")
        let startSwift = CFAbsoluteTimeGetCurrent()
        let lines = MorphSyntaxHighlighter.tokenize("/* start\nend */\n" + body, language: "swift")
        let swiftElapsed = CFAbsoluteTimeGetCurrent() - startSwift
        XCTAssertEqual(lines.count, 1_002)
        XCTAssertEqual(lines[0].first?.kind, .comment)
        XCTAssertEqual(lines[1].first?.kind, .comment)
        XCTAssertLessThan(swiftElapsed, 0.5)
    }

    func testMarkdownLayoutLinearOnPathologicalBackticksAndDoubleStars() {
        // Previously O(N²): hundreds of unmatched backticks and loose bold markers on one line.
        let pathological = String(repeating: "`unclosed ** loose ** text ", count: 300)
        let start = CFAbsoluteTimeGetCurrent()
        let prepared = MorphMarkdownLayout.prepareInlineMarkdown(pathological)
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertFalse(prepared.isEmpty)
        XCTAssertLessThan(elapsed, 0.25)

        // Verify shared inline cache returns identical result on repeat calls.
        let sample = "**Linear 기록(ENG-7908)**을 `swift test`로 검증했습니다."
        let first = MorphMarkdownLayout.parseInlineAttributedString(sample)
        let second = MorphMarkdownLayout.parseInlineAttributedString(sample)
        XCTAssertNotNil(first)
        XCTAssertEqual(first, second)
        XCTAssertEqual(String(first!.characters), "Linear 기록(ENG-7908)을 swift test로 검증했습니다.")
    }

    func testMarkdownDocumentChunksHugeProseSegments() {
        let manyParagraphs = (0..<120).map { "Paragraph \($0) with enough text to represent a real section." }.joined(separator: "\n\n")
        let blocks = MorphMarkdownDocument.parse(manyParagraphs, skipDuplicateTitle: nil, preserveLineBreaks: false)
        let segments = MorphMarkdownDocument.selectableSegments(blocks, preserveLineBreaks: false)
        XCTAssertGreaterThan(segments.count, 1)
        let totalBlocks = segments.reduce(0) { acc, seg in
            if case .text(let run) = seg.content { return acc + run.count }
            return acc + 1
        }
        XCTAssertEqual(totalBlocks, blocks.count)
    }


    func testCodeThreadLinkFastPathOnLargeDraftWithUnresolvableLink() {
        let filler = String(repeating: "plain log line without links\n", count: 5_000)
        let oldDraft = "morph://code/thread/unknown-1\n" + filler
        let newDraft = oldDraft + "x"
        let start = CFAbsoluteTimeGetCurrent()
        let lifted = CodeThreadLink.lifting(from: newDraft, previous: oldDraft) { _ in nil }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertNil(lifted)
        XCTAssertLessThan(elapsed, 0.05)
    }

    func testVoiceDictationReconcileUserEditLargeDraft() {
        let base = String(repeating: "기존에 붙여넣은 긴 텍스트입니다. ", count: 2_000)
        var session = VoiceDictationEditorSession(
            initialText: base,
            selection: VoiceTextRange(location: (base as NSString).length, length: 0)
        )
        let edited = base + "추가"
        let start = CFAbsoluteTimeGetCurrent()
        session.reconcileUserEdit(newText: edited)
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertEqual(session.documentText, edited)
        XCTAssertTrue(session.didManualEdit)
        XCTAssertLessThan(elapsed, 0.05)
    }

    func testStreamingMarkdownSplitStablePrefixParity() {
        let text = "First paragraph.\n\n```swift\nlet a = 1\n\nlet b = 2\n```\n\nLive tail line"
        let split = MorphStreamingMarkdown.splitStablePrefix(text)
        XCTAssertEqual(split.stable, "First paragraph.\n\n```swift\nlet a = 1\n\nlet b = 2\n```")
        XCTAssertEqual(split.liveTail, "Live tail line")
    }
}
