import XCTest
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif
@testable import MorphCore

final class MorphMathDocumentTests: XCTestCase {
    // MARK: - Block Parsing

    func testParsesSingleLineDollarMathBlockWithKoreanText() {
        let formula = #"\text{솔버 CPU} = \text{세션 오픈·재감사 빈도} \times \text{토큰 1건당 시도 수} \times \text{시도 1회당 Chromium·Node CPU}"#
        let md = "계산식:\n$$\(formula)$$\n다음 문단."
        let blocks = MorphMarkdownDocument.parse(md)

        XCTAssertEqual(blocks.count, 3)
        XCTAssertEqual(blocks[0], .paragraph(id: 0, text: "계산식:"))
        XCTAssertEqual(blocks[1], .math(id: 1, text: formula, isClosed: true))
        XCTAssertEqual(blocks[2], .paragraph(id: 2, text: "다음 문단."))
        XCTAssertFalse(MorphMarkdownDocument.isProse(blocks[1], preserveLineBreaks: false))
    }

    func testParsesMultilineDollarMathBlock() {
        let md = """
        앞 문단

        $$
        E = mc^2
        \\int_0^1 x^2 \\, dx = \\frac{1}{3}
        $$

        뒤 문단
        """
        let blocks = MorphMarkdownDocument.parse(md)
        XCTAssertEqual(blocks.count, 3)
        XCTAssertEqual(
            blocks[1],
            .math(id: 1, text: "E = mc^2\n\\int_0^1 x^2 \\, dx = \\frac{1}{3}", isClosed: true)
        )
    }

    func testParsesMultilineDollarMathBlockWithInlineOpeningAndClosing() {
        let md = """
        $$\\begin{aligned}
        a &= b + c \\\\
        d &= e + f
        \\end{aligned}$$
        """
        let blocks = MorphMarkdownDocument.parse(md)
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(
            blocks[0],
            .math(id: 0, text: "\\begin{aligned}\na &= b + c \\\\\nd &= e + f\n\\end{aligned}", isClosed: true)
        )
    }

    func testParsesUnclosedStandaloneDollarBlockForStreaming() {
        let md = "설명\n\n$$\nx = \\frac{1}{2}"
        let blocks = MorphMarkdownDocument.parse(md)
        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(blocks[1], .math(id: 1, text: "x = \\frac{1}{2}", isClosed: false))
    }

    func testDoesNotSwallowDocumentForUnclosedInlinePrefixedDollars() {
        let md = "$$100 비용이 발생함\n다음 문장도 일반 문단"
        let blocks = MorphMarkdownDocument.parse(md)
        XCTAssertEqual(blocks.count, 1)
        guard case .paragraph = blocks[0] else {
            return XCTFail("Expected paragraph, got \(blocks[0])")
        }
    }

    func testDoesNotMisparseMultipleInlineDoubleDollarSpansOnOneLine() {
        let md = "$$a$$ and $$b$$"
        let blocks = MorphMarkdownDocument.parse(md)
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0], .paragraph(id: 0, text: "$$a$$ and $$b$$"))
    }

    func testParsesSingleAndMultilineBracketDisplayMath() {
        let single = #"\[a^2 + b^2 = c^2\]"#
        XCTAssertEqual(
            MorphMarkdownDocument.parse(single),
            [.math(id: 0, text: "a^2 + b^2 = c^2", isClosed: true)]
        )

        let multi = """
        앞 줄
        \\[
        \\sum_{i=1}^{n} i = \\frac{n(n+1)}{2}
        \\]
        뒤 줄
        """
        let blocks = MorphMarkdownDocument.parse(multi)
        XCTAssertEqual(blocks.count, 3)
        XCTAssertEqual(blocks[0], .paragraph(id: 0, text: "앞 줄"))
        XCTAssertEqual(blocks[1], .math(id: 1, text: "\\sum_{i=1}^{n} i = \\frac{n(n+1)}{2}", isClosed: true))
        XCTAssertEqual(blocks[2], .paragraph(id: 2, text: "뒤 줄"))
    }

    func testLeavesDollarBlocksInsideCodeFencesUntouched() {
        let md = """
        ```markdown
        $$a + b$$
        ```
        """
        let blocks = MorphMarkdownDocument.parse(md)
        XCTAssertEqual(blocks, [.code(id: 0, language: "markdown", text: "$$a + b$$", isClosed: true)])
    }

    func testBlockquoteContainingMathIsMarkedNonProse() {
        let md = """
        > 참고 수식:
        > $$x = 1$$
        """
        let blocks = MorphMarkdownDocument.parse(md)
        XCTAssertEqual(blocks.count, 1)
        XCTAssertFalse(MorphMarkdownDocument.isProse(blocks[0], preserveLineBreaks: false))
    }

    func testIsMathLanguageMatchesMathAndKatexOnly() {
        XCTAssertTrue(MorphMarkdownLayout.isMathLanguage("math"))
        XCTAssertTrue(MorphMarkdownLayout.isMathLanguage("MATH"))
        XCTAssertTrue(MorphMarkdownLayout.isMathLanguage("katex"))
        XCTAssertTrue(MorphMarkdownLayout.isMathLanguage("math title=\"eq\""))
        XCTAssertFalse(MorphMarkdownLayout.isMathLanguage("latex"))
        XCTAssertFalse(MorphMarkdownLayout.isMathLanguage("swift"))
        XCTAssertFalse(MorphMarkdownLayout.isMathLanguage(nil))
    }

    // MARK: - Streaming Stability

    func testStreamingSplitNeverSplitsInsideOpenMathBlock() {
        let openMath = "요약 문단.\n\n$$\na = 1\n\nb = 2"
        let openSplit = MorphStreamingMarkdown.splitStablePrefix(openMath)
        XCTAssertEqual(openSplit.stable, "요약 문단.")
        XCTAssertEqual(openSplit.liveTail, "$$\na = 1\n\nb = 2")

        let closedMath = "요약 문단.\n\n$$\na = 1\n\nb = 2\n$$\n\n마무리 문단"
        let closedSplit = MorphStreamingMarkdown.splitStablePrefix(closedMath)
        XCTAssertEqual(closedSplit.stable, "요약 문단.\n\n$$\na = 1\n\nb = 2\n$$")
        XCTAssertEqual(closedSplit.liveTail, "마무리 문단")

        let openBracket = "요약.\n\n\\[\nx = 1\n\ny = 2"
        let bracketSplit = MorphStreamingMarkdown.splitStablePrefix(openBracket)
        XCTAssertEqual(bracketSplit.stable, "요약.")
        XCTAssertEqual(bracketSplit.liveTail, "\\[\nx = 1\n\ny = 2")
    }

    func testStreamingStabilizeDoesNotMutateOpenMathBlocks() {
        let openMulti = "설명\n$$\na * b + **c"
        XCTAssertEqual(MorphStreamingMarkdown.stabilize(openMulti), openMulti)

        let openSingle = #"$$\text{솔버 CPU} = a * b"#
        XCTAssertEqual(MorphStreamingMarkdown.stabilize(openSingle), openSingle)

        let bareOpen = "설명\n$$"
        XCTAssertEqual(MorphStreamingMarkdown.stabilize(bareOpen), "설명")
    }

    // MARK: - Find Skipping

    func testCodeThreadFindSkipsClosedMathBlocksAndKeepsSurroundingOffsets() {
        let md = "CPU 계산:\n\n$$\\text{CPU} = a \\times b$$\n\nCPU 결과 확인."
        let matches = CodeThreadFind.searchMarkdown(md, messageId: "m1", query: "CPU")
        XCTAssertEqual(matches.count, 2)

        let fenced = "CPU 계산:\n\n```math\n\\text{CPU} = a \\times b\n```\n\nCPU 결과 확인."
        let fencedMatches = CodeThreadFind.searchMarkdown(fenced, messageId: "m2", query: "CPU")
        XCTAssertEqual(fencedMatches.count, 2)
    }

    // MARK: - HTML Document Generation

    func testMathDocumentIncludesStrictSandboxAndThemeTokens() {
        let light = MorphMathDocument.build(source: #"x = \frac{1}{2}"#, isDark: false, fontSize: 13.5)
        XCTAssertTrue(light.contains("data-theme=\"light\""))
        XCTAssertTrue(light.contains("color: #161616;"))
        XCTAssertTrue(light.contains("default-src 'none'"))
        XCTAssertTrue(light.contains("font-src data:"))
        XCTAssertTrue(light.contains("displayMode: true"))
        XCTAssertTrue(light.contains("strict: 'ignore'"))
        XCTAssertTrue(light.contains("trust: false"))
        XCTAssertTrue(light.contains(".hangul_fallback"))
        XCTAssertTrue(light.contains("morphInlineHeight"))
        XCTAssertTrue(light.contains("morphInlineStatus"))
        XCTAssertTrue(light.contains("morphInlineAction"))

        let dark = MorphMathDocument.build(source: #"x = \frac{1}{2}"#, isDark: true, fontSize: 14.5)
        XCTAssertTrue(dark.contains("data-theme=\"dark\""))
        XCTAssertTrue(dark.contains("color: #FAFAFA;"))
    }

    #if canImport(JavaScriptCore)
    func testGeneratedMathScriptParsesAsValidJavaScript() throws {
        let html = MorphMathDocument.build(
            source: #"\text{솔버 CPU </script>} = a \times b"#,
            isDark: true,
            fontSize: 14
        )
        let startMarker = "<script>\n"
        let endMarker = "\n</script>"
        let start = try XCTUnwrap(html.range(of: startMarker)?.upperBound)
        let end = try XCTUnwrap(html.range(of: endMarker, range: start..<html.endIndex)?.lowerBound)
        let script = String(html[start..<end])

        let ctx = try XCTUnwrap(JSContext())
        var jsError: String?
        ctx.exceptionHandler = { _, exception in
            jsError = exception?.toString()
        }
        let checkFn = ctx.evaluateScript("(function(src) { new Function(src); return true; })")
        let result = checkFn?.call(withArguments: [script])
        XCTAssertNil(jsError, "math script failed JS parse: \(jsError ?? "")")
        XCTAssertEqual(result?.toBool(), true)
    }
    #endif
}
