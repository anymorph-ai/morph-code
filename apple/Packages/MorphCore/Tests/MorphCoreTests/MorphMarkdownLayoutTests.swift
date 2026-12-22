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
            MorphMarkdownLayout.escapeSingleTildeStrikethrough("2~5~"),
            "2\\~5\\~"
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
        // An unmatched backtick must not swallow subsequent tildes.
        XCTAssertEqual(
            MorphMarkdownLayout.escapeSingleTildeStrikethrough("don`t range 2~5~"),
            "don`t range 2\\~5\\~"
        )
        // Double tilde directly between digits (range typo) must not trigger strikethrough.
        XCTAssertEqual(
            MorphMarkdownLayout.escapeSingleTildeStrikethrough("1~~2 및 3~~4"),
            "1\\~\\~2 및 3\\~\\~4"
        )
    }

    func testParsedInlineMarkdownNeverStrikesNumericRanges() throws {
        let cases = [
            "2~5~",
            "온사이트 10~50 / 오프사이트 300~1,000",
            "약 ~70~80ms 소요",
            "don`t range 2~5~",
            "1~~2 및 3~~4",
        ]
        for sample in cases {
            let parsed = try XCTUnwrap(MorphMarkdownLayout.parseInlineAttributedString(sample))
            XCTAssertEqual(String(parsed.characters), sample)
            for run in parsed.runs {
                XCTAssertFalse(
                    run.inlinePresentationIntent?.contains(.strikethrough) == true,
                    "Unexpected strikethrough in: \(sample)"
                )
            }
        }

        // Explicit ~~strikethrough~~ still works.
        let explicit = try XCTUnwrap(MorphMarkdownLayout.parseInlineAttributedString("기존 ~~삭제됨~~ 유지"))
        XCTAssertEqual(String(explicit.characters), "기존 삭제됨 유지")
        let struckRuns = explicit.runs.filter { $0.inlinePresentationIntent?.contains(.strikethrough) == true }
        XCTAssertEqual(struckRuns.count, 1)
        XCTAssertEqual(String(explicit[struckRuns[0].range].characters), "삭제됨")
    }

    func testParsedInlineMarkdownRendersBoldAroundKoreanAndPunctuation() throws {
        let sentence = "11/25 중간 sync-up 미팅 결과와 **Linear 기록(GTM-203, GTM-207)**을 정리했습니다."
        let parsed = try XCTUnwrap(MorphMarkdownLayout.parseInlineAttributedString(sentence))
        XCTAssertEqual(
            String(parsed.characters),
            "11/25 중간 sync-up 미팅 결과와 Linear 기록(GTM-203, GTM-207)을 정리했습니다."
        )
        let boldRuns = parsed.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
        XCTAssertEqual(boldRuns.count, 1)
        XCTAssertEqual(String(parsed[boldRuns[0].range].characters), "Linear 기록(GTM-203, GTM-207)")

        // Opening punctuation after Hangul and closing punctuation before Hangul.
        let bothSides = try XCTUnwrap(MorphMarkdownLayout.parseInlineAttributedString("우리**(핵심 전략)**은 **100%**의 성과입니다."))
        XCTAssertEqual(String(bothSides.characters), "우리(핵심 전략)은 100%의 성과입니다.")
        let bothBold = bothSides.runs
            .filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
            .map { String(bothSides[$0.range].characters) }
        XCTAssertEqual(bothBold, ["(핵심 전략)", "100%"])

        // Inline code inside bold followed by Korean particle.
        let codeInsideBold = try XCTUnwrap(MorphMarkdownLayout.parseInlineAttributedString("상태 **`In Review`**로 변경"))
        XCTAssertEqual(String(codeInsideBold.characters), "상태 In Review로 변경")
        let codeBoldRuns = codeInsideBold.runs.filter {
            $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
                && $0.inlinePresentationIntent?.contains(.code) == true
        }
        XCTAssertEqual(codeBoldRuns.count, 1)
        XCTAssertEqual(String(codeInsideBold[codeBoldRuns[0].range].characters), "In Review")

        // Bold wrapping multiple inline code spans and parenthesized text followed by Korean particle.
        let multiCodeBold = try XCTUnwrap(
            MorphMarkdownLayout.parseInlineAttributedString(
                "**`gemini-4-hydrogen` (`thinking: medium`)**으로 변경해 프로덕션 반영 및 라이브 검증까지 완료했습니다."
            )
        )
        XCTAssertEqual(
            String(multiCodeBold.characters),
            "gemini-4-hydrogen (thinking: medium)으로 변경해 프로덕션 반영 및 라이브 검증까지 완료했습니다."
        )
        let multiCodeBoldText = multiCodeBold.runs
            .filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
            .map { String(multiCodeBold[$0.range].characters) }
            .joined()
        XCTAssertEqual(multiCodeBoldText, "gemini-4-hydrogen (thinking: medium)")

        // Symbols/emoji immediately before opening `**(` (CommonMark 0.30 treats Sm/So as non-punctuation).
        let symbolPrefix = try XCTUnwrap(MorphMarkdownLayout.parseInlineAttributedString("✅**(중요)** 및 →**(핵심)** 확인"))
        XCTAssertEqual(String(symbolPrefix.characters), "✅(중요) 및 →(핵심) 확인")
        let symbolBold = symbolPrefix.runs
            .filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
            .map { String(symbolPrefix[$0.range].characters) }
        XCTAssertEqual(symbolBold, ["(중요)", "(핵심)"])

        // Strikethrough and underscore bold around punctuation + Korean particles, without breaking snake_case.
        let strikeAndUnderscore = try XCTUnwrap(
            MorphMarkdownLayout.parseInlineAttributedString("~~취소(괄호)~~을, ~~`old_fn`~~을, __굵게(괄호)__을, foo__bar__baz 유지")
        )
        XCTAssertEqual(String(strikeAndUnderscore.characters), "취소(괄호)을, old_fn을, 굵게(괄호)을, foo__bar__baz 유지")
        let struckTexts = strikeAndUnderscore.runs
            .filter { $0.inlinePresentationIntent?.contains(.strikethrough) == true }
            .map { String(strikeAndUnderscore[$0.range].characters) }
        XCTAssertEqual(struckTexts, ["취소(괄호)", "old_fn"])
        let underscoreBoldTexts = strikeAndUnderscore.runs
            .filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
            .map { String(strikeAndUnderscore[$0.range].characters) }
        XCTAssertEqual(underscoreBoldTexts, ["굵게(괄호)"])

        // Bare URLs containing tildes must keep clean URLs without escaped backslashes.
        let urlWithTilde = try XCTUnwrap(MorphMarkdownLayout.parseInlineAttributedString("참고: https://example.com/~user/a~b 확인"))
        XCTAssertEqual(String(urlWithTilde.characters), "참고: https://example.com/~user/a~b 확인")
        XCTAssertEqual(urlWithTilde.runs.compactMap(\.link).first?.absoluteString, "https://example.com/~user/a~b")
    }

    func testHeadingParsingSupportsAllSixLevels() {
        XCTAssertEqual(MorphMarkdownLayout.parseHeading("# 제목")?.level, 1)
        XCTAssertEqual(MorphMarkdownLayout.parseHeading("## 2. Linear 기록 현황")?.level, 2)
        XCTAssertEqual(MorphMarkdownLayout.parseHeading("### 소제목")?.level, 3)
        let h4 = MorphMarkdownLayout.parseHeading("#### ① GTM-203 — 11/25 sync-up 답변")
        XCTAssertEqual(h4?.level, 4)
        XCTAssertEqual(h4?.text, "① GTM-203 — 11/25 sync-up 답변")
        XCTAssertEqual(MorphMarkdownLayout.parseHeading("##### 5단계")?.level, 5)
        XCTAssertEqual(MorphMarkdownLayout.parseHeading("###### 6단계")?.level, 6)
        XCTAssertEqual(MorphMarkdownLayout.parseHeading("####\u{00A0}NBSP 제목")?.text, "NBSP 제목")
        XCTAssertEqual(MorphMarkdownLayout.parseHeading("**#### 볼드 감싼 제목**")?.level, 4)
        XCTAssertEqual(MorphMarkdownLayout.parseHeading("**#### 볼드 감싼 제목**")?.text, "볼드 감싼 제목")
        XCTAssertEqual(MorphMarkdownLayout.parseHeading("####공백없는제목")?.level, 4)
        XCTAssertEqual(MorphMarkdownLayout.parseHeading("####공백없는제목")?.text, "공백없는제목")
        XCTAssertNil(MorphMarkdownLayout.parseHeading("####### 너무 많음"))
        XCTAssertNil(MorphMarkdownLayout.parseHeading("#해시태그"))
    }

    func testLooseBoldNestedEmphasisAndMultilineEmphasisRenderWithoutLiteralAsterisks() throws {
        // Accidental spaces inside `** ... **` outside code spans should render as bold.
        let loose = try XCTUnwrap(MorphMarkdownLayout.parseInlineAttributedString("** 주의 ** 사항과 `** raw **` 보존"))
        XCTAssertEqual(String(loose.characters), "주의 사항과 ** raw ** 보존")
        let looseBold = loose.runs
            .filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
            .map { String(loose[$0.range].characters) }
        XCTAssertEqual(looseBold, ["주의"])

        // Two normal bold spans separated by plain text must NEVER be misread as a loose `** ... **` span.
        let adjacentBold = try XCTUnwrap(
            MorphMarkdownLayout.parseInlineAttributedString(
                "**텍스트:** 설명과 **다른(것)**을 확인하고 **`A`** 및 **`B`**를 비교"
            )
        )
        XCTAssertEqual(String(adjacentBold.characters), "텍스트: 설명과 다른(것)을 확인하고 A 및 B를 비교")
        let adjacentBoldRuns = adjacentBold.runs
            .filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
            .map { String(adjacentBold[$0.range].characters) }
        XCTAssertEqual(adjacentBoldRuns, ["텍스트:", "다른(것)", "A", "B"])

        // Unmatched leading `** ` must not steal the opener of a subsequent `**normal**` span.
        let unmatchedLoose = try XCTUnwrap(MorphMarkdownLayout.parseInlineAttributedString("** 미완성 **정상** 끝"))
        XCTAssertEqual(String(unmatchedLoose.characters), "** 미완성 정상 끝")
        let unmatchedBoldRuns = unmatchedLoose.runs
            .filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
            .map { String(unmatchedLoose[$0.range].characters) }
        XCTAssertEqual(unmatchedBoldRuns, ["정상"])

        // Nested `**... *...***` followed by Korean particle.
        let nested = try XCTUnwrap(MorphMarkdownLayout.parseInlineAttributedString("**핵심 *항목(1)***을 확인"))
        XCTAssertEqual(String(nested.characters), "핵심 항목(1)을 확인")
        XCTAssertFalse(String(nested.characters).contains("*"))

        // Bold spanning a single newline (preserveLineBreaks mode).
        let multiline = try XCTUnwrap(MorphMarkdownLayout.parseInlineAttributedString("**첫 줄\n둘째 줄(설명)**을 참고"))
        XCTAssertEqual(String(multiline.characters), "첫 줄\n둘째 줄(설명)을 참고")
        XCTAssertFalse(String(multiline.characters).contains("*"))
    }

    func testListAndTableMarkersHandleTabsEscapedPipesAndSeparatorValidation() {
        XCTAssertEqual(MorphMarkdownLayout.parseBulletMarker("*\t탭 불릿"), "탭 불릿")
        XCTAssertEqual(MorphMarkdownLayout.parseBulletMarker("-\u{00A0}NBSP 불릿"), "NBSP 불릿")
        XCTAssertEqual(MorphMarkdownLayout.parseNumberedMarker("1.\t탭 번호")?.rest, "탭 번호")
        XCTAssertEqual(MorphMarkdownLayout.parseTaskMarker("*\t[x] 완료")?.checked, true)
        XCTAssertEqual(MorphMarkdownLayout.parseTaskMarker("*\t[x] 완료")?.rest, "완료")

        XCTAssertTrue(MorphMarkdownLayout.isTableSeparatorRow("| --- | :---: | ---: |"))
        XCTAssertFalse(MorphMarkdownLayout.isTableSeparatorRow("| 일반 | 데이터 | 행 |"))
        XCTAssertEqual(MorphMarkdownLayout.splitTableRow("| A \\| B | C |"), ["A | B", "C"])
    }

    func testListDepthTrackingHandlesTwoAndFourSpaceIndentation() {
        var stack: [Int] = []
        XCTAssertEqual(MorphMarkdownLayout.resolveListDepth(columns: 0, indentStack: &stack), 0)
        XCTAssertEqual(MorphMarkdownLayout.resolveListDepth(columns: 2, indentStack: &stack), 1)
        XCTAssertEqual(MorphMarkdownLayout.resolveListDepth(columns: 4, indentStack: &stack), 2)
        XCTAssertEqual(MorphMarkdownLayout.resolveListDepth(columns: 2, indentStack: &stack), 1)
        XCTAssertEqual(MorphMarkdownLayout.resolveListDepth(columns: 0, indentStack: &stack), 0)

        // 4-space nested lists should map to depth 1, not depth 2.
        stack = []
        XCTAssertEqual(MorphMarkdownLayout.resolveListDepth(columns: 0, indentStack: &stack), 0)
        XCTAssertEqual(MorphMarkdownLayout.resolveListDepth(columns: 4, indentStack: &stack), 1)
        XCTAssertEqual(MorphMarkdownLayout.resolveListDepth(columns: 8, indentStack: &stack), 2)
        XCTAssertEqual(MorphMarkdownLayout.resolveListDepth(columns: 0, indentStack: &stack), 0)
    }

    func testNestedListSpacingTightensChildrenAndSeparatesReturnToParent() {
        let enterChild = MorphMarkdownLayout.topSpacing(previous: .bullet(depth: 0), current: .numbered(depth: 1))
        let siblingChild = MorphMarkdownLayout.topSpacing(previous: .numbered(depth: 1), current: .numbered(depth: 1))
        let exitToParent = MorphMarkdownLayout.topSpacing(previous: .numbered(depth: 1), current: .bullet(depth: 0))
        let topSibling = MorphMarkdownLayout.topSpacing(previous: .bullet(depth: 0), current: .bullet(depth: 0))
        let headingToSubheading = MorphMarkdownLayout.topSpacing(previous: .heading(2), current: .heading(4))

        XCTAssertLessThan(enterChild, topSibling)
        XCTAssertEqual(enterChild, siblingChild)
        XCTAssertGreaterThan(exitToParent, topSibling)
        XCTAssertLessThan(headingToSubheading, MorphMarkdownLayout.topSpacing(previous: .paragraph(isStandaloneEmphasis: false), current: .heading(4)))

        // Breathing rhythm values tuned for Korean/English readability alongside macOS 6pt / iOS 6.5pt line spacing.
        XCTAssertEqual(topSibling, 7)
        XCTAssertEqual(enterChild, 5)
        XCTAssertEqual(exitToParent, 9)
        XCTAssertEqual(MorphMarkdownLayout.topSpacing(previous: .paragraph(isStandaloneEmphasis: false), current: .paragraph(isStandaloneEmphasis: false)), 14)
        XCTAssertEqual(MorphMarkdownLayout.topSpacing(previous: .paragraph(isStandaloneEmphasis: false), current: .paragraph(isStandaloneEmphasis: true)), 16)
        XCTAssertEqual(MorphMarkdownLayout.topSpacing(previous: .paragraph(isStandaloneEmphasis: true), current: .paragraph(isStandaloneEmphasis: false)), 5)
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

    func testCodeBlockHorizontalScrollThresholdAvoidsNestedScrollViewsForFittingCode() {
        let shortCode = """
        func prewarmThread(_ id: String, messages: [CodeMessage]) {
            MorphMarkdownText.prewarm(messages: messages, tailLimit: 24, linkFiles: true)
            print(id)
        }
        """
        XCTAssertFalse(MorphMarkdownLayout.codeBlockNeedsHorizontalScroll(
            code: shortCode,
            fontSize: 12,
            availableWidth: 760
        ))
        // Same code overflows on a narrow phone column (~340pt).
        XCTAssertTrue(MorphMarkdownLayout.codeBlockNeedsHorizontalScroll(
            code: shortCode,
            fontSize: 12,
            availableWidth: 340
        ))

        let wideCode = "let veryLongIdentifier = \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\""
        XCTAssertTrue(MorphMarkdownLayout.codeBlockNeedsHorizontalScroll(
            code: wideCode,
            fontSize: 12,
            availableWidth: 760
        ))

        // Wide CJK glyphs count roughly 2 columns so Korean comments/strings never clip.
        let wideKoreanCode = "// " + String(repeating: "가나다라마바사아자차", count: 6)
        XCTAssertTrue(MorphMarkdownLayout.codeBlockNeedsHorizontalScroll(
            code: wideKoreanCode,
            fontSize: 12,
            availableWidth: 760
        ))

        XCTAssertFalse(MorphMarkdownLayout.codeBlockNeedsHorizontalScroll(
            code: "",
            fontSize: 12,
            availableWidth: 760
        ))
        XCTAssertFalse(MorphMarkdownLayout.codeBlockNeedsHorizontalScroll(
            code: wideCode,
            fontSize: 12,
            availableWidth: 0
        ))
    }

    func testHorizontalScrollContainerSizePreservesIdealHeightAndReservesLegacyScroller() {
        // Overflowing code block with overlay / hidden scroller keeps exact ideal height at proposed width.
        XCTAssertEqual(
            MorphMarkdownLayout.horizontalScrollContainerSize(
                proposedWidth: 704,
                idealWidth: 1988,
                idealHeight: 152,
                legacyHorizontalScrollerHeight: 0
            ),
            .init(width: 704, height: 152)
        )

        // Wide table with legacy horizontal scroller reserves scroller height so the last row is not clipped.
        XCTAssertEqual(
            MorphMarkdownLayout.horizontalScrollContainerSize(
                proposedWidth: 704,
                idealWidth: 960,
                idealHeight: 195,
                legacyHorizontalScrollerHeight: 17,
                autohidesScrollers: true
            ),
            .init(width: 704, height: 212)
        )

        // Non-overflowing content with autohiding legacy scroller does not add dead vertical padding.
        XCTAssertEqual(
            MorphMarkdownLayout.horizontalScrollContainerSize(
                proposedWidth: 760,
                idealWidth: 640,
                idealHeight: 120,
                legacyHorizontalScrollerHeight: 17,
                autohidesScrollers: true
            ),
            .init(width: 760, height: 120)
        )
        XCTAssertEqual(
            MorphMarkdownLayout.horizontalScrollContainerSize(
                proposedWidth: 760,
                idealWidth: 640,
                idealHeight: 120,
                legacyHorizontalScrollerHeight: 17,
                autohidesScrollers: false
            ),
            .init(width: 760, height: 137)
        )

        // Unspecified or infinite width proposals fall back to finite ideal width.
        XCTAssertEqual(
            MorphMarkdownLayout.horizontalScrollContainerSize(
                proposedWidth: nil,
                idealWidth: 960,
                idealHeight: 195,
                legacyHorizontalScrollerHeight: 17,
                autohidesScrollers: true
            ),
            .init(width: 960, height: 195)
        )
        XCTAssertEqual(
            MorphMarkdownLayout.horizontalScrollContainerSize(
                proposedWidth: .infinity,
                idealWidth: 960,
                idealHeight: 195,
                legacyHorizontalScrollerHeight: 17,
                autohidesScrollers: true
            ),
            .init(width: 960, height: 195)
        )

        // Zero or non-finite content heights never add scroller height or propagate NaN/negatives.
        XCTAssertEqual(
            MorphMarkdownLayout.horizontalScrollContainerSize(
                proposedWidth: 704,
                idealWidth: .nan,
                idealHeight: 0,
                legacyHorizontalScrollerHeight: 17
            ),
            .init(width: 704, height: 0)
        )
        XCTAssertEqual(
            MorphMarkdownLayout.horizontalScrollContainerSize(
                proposedWidth: -10,
                idealWidth: 500,
                idealHeight: -5,
                legacyHorizontalScrollerHeight: .infinity
            ),
            .init(width: 500, height: 0)
        )
    }

    func testMermaidLanguageDetectionMatchesInfoStringFirstToken() {
        XCTAssertTrue(MorphMarkdownLayout.isMermaidLanguage("mermaid"))
        XCTAssertTrue(MorphMarkdownLayout.isMermaidLanguage("MERMAID"))
        XCTAssertTrue(MorphMarkdownLayout.isMermaidLanguage("  Mermaid  title=flow "))
        XCTAssertFalse(MorphMarkdownLayout.isMermaidLanguage("mermaidjs"))
        XCTAssertFalse(MorphMarkdownLayout.isMermaidLanguage("swift"))
        XCTAssertFalse(MorphMarkdownLayout.isMermaidLanguage("   "))
        XCTAssertFalse(MorphMarkdownLayout.isMermaidLanguage(nil))
    }

    func testMermaidSourceJSONEncodingEscapesScriptTerminatorsAndLineSeparators() throws {
        let raw = "flowchart TD\n  A[\"</script><!--\u{2028}\u{2029}한글\"] --> B"
        let encoded = MorphMarkdownLayout.encodeJavaScriptStringLiteralArray(raw)
        XCTAssertFalse(encoded.contains("</script>"))
        XCTAssertFalse(encoded.contains("<!--"))
        XCTAssertFalse(encoded.contains("\u{2028}"))
        XCTAssertFalse(encoded.contains("\u{2029}"))
        let data = try XCTUnwrap(encoded.data(using: .utf8))
        let decoded = try JSONDecoder().decode([String].self, from: data)
        XCTAssertEqual(decoded, [raw])
    }
}
