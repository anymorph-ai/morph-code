import XCTest
@testable import MorphCore

final class CodeThreadTitlePartsTests: XCTestCase {
    func testParsesSingleLinearIssueTag() {
        let parts = CodeThreadTitleParts.parse("[ENG-7603] App 아이콘 검증")
        XCTAssertEqual(parts.tags, ["ENG-7603"])
        XCTAssertEqual(parts.body, "App 아이콘 검증")
        XCTAssertTrue(parts.hasTags)
    }

    func testParsesMorphReportAndSpaceSeparatedTags() {
        let report = CodeThreadTitleParts.parse("[MR-0005] Gmail 초안 첨부 지원")
        XCTAssertEqual(report.tags, ["MR-0005"])
        XCTAssertEqual(report.body, "Gmail 초안 첨부 지원")

        let spaced = CodeThreadTitleParts.parse("[ENG 2030] Researcher 로직 완성")
        XCTAssertEqual(spaced.tags, ["ENG 2030"])
        XCTAssertEqual(spaced.body, "Researcher 로직 완성")
    }

    func testParsesMultipleLeadingTagsUpToLimit() {
        let two = CodeThreadTitleParts.parse("[ENG-123] [QA] 로그인 수정")
        XCTAssertEqual(two.tags, ["ENG-123", "QA"])
        XCTAssertEqual(two.body, "로그인 수정")

        let four = CodeThreadTitleParts.parse("[A] [B] [C] [D] 제목")
        XCTAssertEqual(four.tags, ["A", "B", "C"])
        XCTAssertEqual(four.body, "[D] 제목")
    }

    func testTrimsWhitespaceAroundTagAndAllowsNoSpaceAfterBracket() {
        let parts = CodeThreadTitleParts.parse("  [ ENG-7660 ]Google SERP 현황판 개선  ")
        XCTAssertEqual(parts.tags, ["ENG-7660"])
        XCTAssertEqual(parts.body, "Google SERP 현황판 개선")
    }

    func testKeepsPlainTitleUnchanged() {
        let parts = CodeThreadTitleParts.parse("두 번째 항목 클릭 오류 수정")
        XCTAssertEqual(parts.tags, [])
        XCTAssertEqual(parts.body, "두 번째 항목 클릭 오류 수정")
        XCTAssertFalse(parts.hasTags)
    }

    func testFallsBackToOriginalWhenNothingRemainsAfterTags() {
        let single = CodeThreadTitleParts.parse("[ENG-7603]")
        XCTAssertEqual(single.tags, [])
        XCTAssertEqual(single.body, "[ENG-7603]")

        let multiple = CodeThreadTitleParts.parse("[ENG-7603] [WIP]")
        XCTAssertEqual(multiple.tags, [])
        XCTAssertEqual(multiple.body, "[ENG-7603] [WIP]")
    }

    func testIgnoresMalformedMidTitleOverlongAndMultilineBrackets() {
        for raw in [
            "[] 빈 태그",
            "[   ] 공백 태그",
            "[ENG-7603 닫히지 않은 태그",
            "[outer [inner]] 중첩 태그",
            "API 응답 [200] 확인",
            "[ENG\n123] 줄바꿈 태그",
            "[1234567890123456789012345] 25자 초과 태그",
        ] {
            let parts = CodeThreadTitleParts.parse(raw)
            XCTAssertEqual(parts.tags, [], "Expected no tags for: \(raw)")
            XCTAssertEqual(parts.body, raw)
        }

        let exactLimit = CodeThreadTitleParts.parse("[123456789012345678901234] 24자 허용")
        XCTAssertEqual(exactLimit.tags, ["123456789012345678901234"])
        XCTAssertEqual(exactLimit.body, "24자 허용")
    }

    func testSupportsKoreanAndSlashTags() {
        let parts = CodeThreadTitleParts.parse("[긴급] [PR/312] 배포 확인")
        XCTAssertEqual(parts.tags, ["긴급", "PR/312"])
        XCTAssertEqual(parts.body, "배포 확인")
    }

    func testProjectSpacingCompactsCollapsedFoldersAndSeparatesExpandedGroups() {
        XCTAssertEqual(
            CodeSidebarProjectSpacing.topPadding(isFirstVisible: true, previousProjectExpanded: false),
            CodeSidebarProjectSpacing.firstProjectTop
        )
        XCTAssertEqual(
            CodeSidebarProjectSpacing.topPadding(isFirstVisible: false, previousProjectExpanded: false),
            CodeSidebarProjectSpacing.afterCollapsedTop
        )
        XCTAssertEqual(
            CodeSidebarProjectSpacing.topPadding(isFirstVisible: false, previousProjectExpanded: true),
            CodeSidebarProjectSpacing.afterExpandedTop
        )
        XCTAssertLessThan(
            CodeSidebarProjectSpacing.afterCollapsedTop,
            CodeSidebarProjectSpacing.afterExpandedTop
        )
    }

    func testFolderAfterExpandedFolderAddsOnlyASmallStep() {
        // An expanded folder's last thread already ends on its own row padding, so the next folder adds a small
        // step over the collapsed rhythm instead of opening a second gap (ENG-7671 follow-up).
        XCTAssertLessThanOrEqual(CodeSidebarProjectSpacing.afterExpandedTop, 4)
        XCTAssertLessThanOrEqual(
            CodeSidebarProjectSpacing.afterExpandedTop - CodeSidebarProjectSpacing.afterCollapsedTop,
            3
        )
    }

    func testFolderRowHeightExpandsOnTouchAndKeepsDesktopCompact() {
        XCTAssertEqual(CodeSidebarProjectSpacing.folderRowHeight(isTouchPlatform: false), 28)
        XCTAssertEqual(CodeSidebarProjectSpacing.folderRowHeight(isTouchPlatform: true), 38)
        XCTAssertGreaterThan(
            CodeSidebarProjectSpacing.folderRowHeight(isTouchPlatform: true),
            CodeSidebarProjectSpacing.folderRowHeight(isTouchPlatform: false)
        )
    }

    func testTouchThreadRowSpacingExpandsSiblingsAndTightensDelegatedFamilies() {
        // Desktop stays unchanged at 6pt vertical padding and 1pt outer insets.
        let desktop = CodeSidebarProjectSpacing.threadRowSpacing(isTouchPlatform: false, hasSubtitle: false)
        XCTAssertEqual(desktop, CodeSidebarThreadRowSpacing(verticalPadding: 6, topInset: 1, bottomInset: 1))
        let desktopNested = CodeSidebarProjectSpacing.threadRowSpacing(
            isTouchPlatform: false,
            hasSubtitle: false,
            isNested: true
        )
        XCTAssertEqual(desktopNested, desktop)

        // Touch standalone single-line rows expand to 11pt padding (24pt text-to-text rhythm).
        let touchSingle = CodeSidebarProjectSpacing.threadRowSpacing(isTouchPlatform: true, hasSubtitle: false)
        XCTAssertEqual(touchSingle, CodeSidebarThreadRowSpacing(verticalPadding: 11, topInset: 1, bottomInset: 1))
        let touchTwoLine = CodeSidebarProjectSpacing.threadRowSpacing(isTouchPlatform: true, hasSubtitle: true)
        XCTAssertEqual(touchTwoLine, CodeSidebarThreadRowSpacing(verticalPadding: 8, topInset: 1, bottomInset: 1))

        // Parent -> delegated child tightens inner gap while preserving outer sibling rhythm.
        let parent = CodeSidebarProjectSpacing.threadRowSpacing(
            isTouchPlatform: true,
            hasSubtitle: false,
            isNested: false,
            followedByNested: true
        )
        let child = CodeSidebarProjectSpacing.threadRowSpacing(
            isTouchPlatform: true,
            hasSubtitle: false,
            isNested: true,
            followedByNested: false
        )
        XCTAssertEqual(parent.topHalfGap, touchSingle.topHalfGap)
        XCTAssertEqual(child.bottomHalfGap, touchSingle.bottomHalfGap)
        XCTAssertLessThan(parent.bottomHalfGap + child.topHalfGap, touchSingle.topHalfGap + touchSingle.bottomHalfGap)
        XCTAssertEqual(parent.bottomHalfGap + child.topHalfGap, 10)

        // Nested row leading indent: touch aligns depth 1 flush with parent title's rail, stepping by 14pt at depth 2+.
        XCTAssertEqual(CodeSidebarProjectSpacing.nestedRowLeadingIndent(depth: 0, isTouchPlatform: true), 0)
        XCTAssertEqual(CodeSidebarProjectSpacing.nestedRowLeadingIndent(depth: 1, isTouchPlatform: true), 0)
        XCTAssertEqual(CodeSidebarProjectSpacing.nestedRowLeadingIndent(depth: 2, isTouchPlatform: true), 14)
        XCTAssertEqual(CodeSidebarProjectSpacing.nestedRowLeadingIndent(depth: 1, isTouchPlatform: false), 14)
        XCTAssertEqual(CodeSidebarProjectSpacing.nestedRowLeadingIndent(depth: 2, isTouchPlatform: false), 28)
    }

    func testSectionDividersAndProjectSpacingSeparateMacroGroupsOnTouchOnly() {
        XCTAssertEqual(
            CodeSidebarProjectSpacing.topPadding(isFirstVisible: false, previousProjectExpanded: true, isTouchPlatform: true),
            CodeSidebarProjectSpacing.touchAfterExpandedTop
        )
        XCTAssertGreaterThan(
            CodeSidebarProjectSpacing.topPadding(isFirstVisible: false, previousProjectExpanded: true, isTouchPlatform: true),
            CodeSidebarProjectSpacing.topPadding(isFirstVisible: false, previousProjectExpanded: true, isTouchPlatform: false)
        )
        XCTAssertTrue(
            CodeSidebarProjectSpacing.showsSectionDividerBeforeProject(
                isFirstVisible: true,
                hasPrecedingSection: true,
                previousProjectExpanded: false,
                isTouchPlatform: true
            )
        )
        XCTAssertFalse(
            CodeSidebarProjectSpacing.showsSectionDividerBeforeProject(
                isFirstVisible: true,
                hasPrecedingSection: false,
                previousProjectExpanded: false,
                isTouchPlatform: true
            )
        )
        XCTAssertTrue(
            CodeSidebarProjectSpacing.showsSectionDividerBeforeProject(
                isFirstVisible: false,
                hasPrecedingSection: false,
                previousProjectExpanded: true,
                isTouchPlatform: true
            )
        )
        XCTAssertFalse(
            CodeSidebarProjectSpacing.showsSectionDividerBeforeProject(
                isFirstVisible: false,
                hasPrecedingSection: true,
                previousProjectExpanded: false,
                isTouchPlatform: true
            )
        )
        XCTAssertFalse(
            CodeSidebarProjectSpacing.showsSectionDividerBeforeProject(
                isFirstVisible: true,
                hasPrecedingSection: true,
                previousProjectExpanded: true,
                isTouchPlatform: false
            )
        )
    }

    func testPinnedRowPolicyAndTitleHierarchyOnTouch() {
        XCTAssertTrue(CodeSidebarPinnedRowPolicy.showsProjectSubtitle(entryDepth: 0, projectId: "p1", parentProjectId: nil))
        XCTAssertFalse(CodeSidebarPinnedRowPolicy.showsProjectSubtitle(entryDepth: 1, projectId: "p1", parentProjectId: "p1"))
        XCTAssertTrue(CodeSidebarPinnedRowPolicy.showsProjectSubtitle(entryDepth: 1, projectId: "p2", parentProjectId: "p1"))

        XCTAssertFalse(CodeSidebarPinnedRowPolicy.showsTrailingPinMark(isTouchPlatform: true, inPinnedSection: true, isPinned: true))
        XCTAssertTrue(CodeSidebarPinnedRowPolicy.showsTrailingPinMark(isTouchPlatform: false, inPinnedSection: true, isPinned: true))

        XCTAssertEqual(
            CodeSidebarThreadRowHierarchy.resolve(isTouchPlatform: false, isNested: false, inPinnedSection: true, needsAttention: true),
            CodeSidebarThreadRowHierarchy(emphasizesTitle: false, isSubordinate: false)
        )
        XCTAssertEqual(
            CodeSidebarThreadRowHierarchy.resolve(isTouchPlatform: true, isNested: false, inPinnedSection: false, needsAttention: true),
            CodeSidebarThreadRowHierarchy(emphasizesTitle: true, isSubordinate: false)
        )
        XCTAssertEqual(
            CodeSidebarThreadRowHierarchy.resolve(isTouchPlatform: true, isNested: false, inPinnedSection: false, needsAttention: false),
            CodeSidebarThreadRowHierarchy(emphasizesTitle: false, isSubordinate: false)
        )
        XCTAssertEqual(
            CodeSidebarThreadRowHierarchy.resolve(isTouchPlatform: true, isNested: true, inPinnedSection: false, needsAttention: false),
            CodeSidebarThreadRowHierarchy(emphasizesTitle: false, isSubordinate: true)
        )
        XCTAssertEqual(
            CodeSidebarThreadRowHierarchy.resolve(isTouchPlatform: true, isNested: true, inPinnedSection: true, needsAttention: true),
            CodeSidebarThreadRowHierarchy(emphasizesTitle: false, isSubordinate: false)
        )
    }

    func testSidebarActionMetricsSeparateMenuFromProjectComposeAndAlignTrailingRail() {
        let desktop = CodeSidebarActionMetrics.resolve(isTouchPlatform: false)
        let touch = CodeSidebarActionMetrics.resolve(isTouchPlatform: true)

        for metrics in [desktop, touch] {
            XCTAssertEqual(metrics.createMenuSymbol, "plus")
            XCTAssertEqual(metrics.projectComposeSymbol, "square.and.pencil")
            XCTAssertNotEqual(metrics.createMenuSymbol, metrics.projectComposeSymbol)
            XCTAssertEqual(
                metrics.createMenuCenterFromTrailingEdge,
                metrics.projectComposeCenterFromTrailingEdge,
                accuracy: 0.001
            )
            XCTAssertEqual(metrics.createMenuCenterFromTrailingEdge, 28, accuracy: 0.001)
        }

        // Desktop stays compact inside the 28pt folder row while giving the compound compose glyph crisp 13pt clarity.
        XCTAssertGreaterThanOrEqual(desktop.projectComposeIconSize, 13)
        XCTAssertLessThanOrEqual(
            desktop.projectComposeButtonSize,
            CodeSidebarProjectSpacing.folderRowHeight(isTouchPlatform: false)
        )

        // Touch enlarges both icons and hit targets so per-project compose matches the 15pt folder icon and avoids mis-taps.
        XCTAssertGreaterThanOrEqual(touch.createMenuButtonSize, 36)
        XCTAssertGreaterThanOrEqual(touch.projectComposeButtonSize, 36)
        XCTAssertLessThanOrEqual(
            touch.projectComposeButtonSize,
            CodeSidebarProjectSpacing.folderRowHeight(isTouchPlatform: true)
        )
        XCTAssertGreaterThan(touch.createMenuIconSize, desktop.createMenuIconSize)
        XCTAssertGreaterThan(touch.projectComposeIconSize, desktop.projectComposeIconSize)
        XCTAssertGreaterThan(touch.groupAddIconSize, desktop.groupAddIconSize)
        XCTAssertGreaterThan(touch.groupAddButtonSize, desktop.groupAddButtonSize)
    }
}
