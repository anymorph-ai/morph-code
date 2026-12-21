import XCTest
@testable import MorphCore

final class CodeOverviewSupportTests: XCTestCase {
    private func makeSideChat(
        id: String,
        title: String,
        status: String = "idle",
        updatedAt: String = "2026-12-12T00:10:00Z"
    ) -> CodeThread {
        CodeThread(
            id: id,
            projectId: "proj-1",
            memberId: "mem-1",
            title: title,
            model: "codex/gpt-5",
            provider: "codex",
            executionTarget: .local,
            accessMode: .plan,
            status: status,
            unreadCount: 0,
            createdAt: "2026-12-12T00:00:00Z",
            updatedAt: updatedAt,
            parentThreadId: "thr-parent",
            kind: "side"
        )
    }

    private func makeMessage(
        id: String,
        threadId: String,
        role: String,
        content: String
    ) -> CodeMessage {
        CodeMessage(
            id: id,
            threadId: threadId,
            role: role,
            content: content,
            createdAt: "2026-12-12T00:05:00Z"
        )
    }

    func testCardPresentationAutoShowsInlineAtDefaultWindowWidthOnlyWhenOverviewHasContent() {
        // Default Morph window (1180pt - 272pt sidebar = 908pt canvas) + side chats -> inline beside conversation
        XCTAssertEqual(
            CodeOverviewCardPolicy.presentation(
                hasActiveThread: true,
                hasOverviewContent: true,
                isInspectorPresented: false,
                canvasWidth: 908,
                isHiddenForThread: false,
                isExplicitlyShown: false
            ),
            .inlineSide
        )

        // Default window + 0 overview items -> never auto-shown
        XCTAssertEqual(
            CodeOverviewCardPolicy.presentation(
                hasActiveThread: true,
                hasOverviewContent: false,
                isInspectorPresented: false,
                canvasWidth: 908,
                isHiddenForThread: false,
                isExplicitlyShown: false
            ),
            .hidden
        )

        // Explicitly summoned when empty -> dismissible floating overlay without shifting layout
        XCTAssertEqual(
            CodeOverviewCardPolicy.presentation(
                hasActiveThread: true,
                hasOverviewContent: false,
                isInspectorPresented: false,
                canvasWidth: 908,
                isHiddenForThread: false,
                isExplicitlyShown: true
            ),
            .floatingOverlay
        )

        // Explicitly hidden for this thread -> stays hidden even with content and room
        XCTAssertEqual(
            CodeOverviewCardPolicy.presentation(
                hasActiveThread: true,
                hasOverviewContent: true,
                isInspectorPresented: false,
                canvasWidth: 908,
                isHiddenForThread: true,
                isExplicitlyShown: false
            ),
            .hidden
        )

        // Opening right inspector hides inline card automatically
        XCTAssertEqual(
            CodeOverviewCardPolicy.presentation(
                hasActiveThread: true,
                hasOverviewContent: true,
                isInspectorPresented: true,
                canvasWidth: 1180,
                isHiddenForThread: false,
                isExplicitlyShown: false
            ),
            .hidden
        )

        // Narrow window (< inlineMinCanvasWidth) hides inline card automatically, shows overlay only when explicitly opened
        XCTAssertEqual(
            CodeOverviewCardPolicy.presentation(
                hasActiveThread: true,
                hasOverviewContent: true,
                isInspectorPresented: false,
                canvasWidth: 720,
                isHiddenForThread: false,
                isExplicitlyShown: false
            ),
            .hidden
        )
        XCTAssertEqual(
            CodeOverviewCardPolicy.presentation(
                hasActiveThread: true,
                hasOverviewContent: true,
                isInspectorPresented: false,
                canvasWidth: 720,
                isHiddenForThread: false,
                isExplicitlyShown: true
            ),
            .floatingOverlay
        )

        // No active thread -> always hidden
        XCTAssertEqual(
            CodeOverviewCardPolicy.presentation(
                hasActiveThread: false,
                hasOverviewContent: true,
                isInspectorPresented: false,
                canvasWidth: 1200,
                isHiddenForThread: false,
                isExplicitlyShown: true
            ),
            .hidden
        )
    }

    func testCardToggleHidesAndRestoresPerThreadInlineAndOverlayCleanly() {
        // Toggle off while inline -> marks this thread hidden
        let hideInline = CodeOverviewCardPolicy.toggle(
            isInCodeThreads: true,
            hasActiveThread: true,
            hasOverviewContent: true,
            isInspectorPresented: false,
            canvasWidth: 908,
            isHiddenForThread: false,
            isExplicitlyShown: false
        )
        XCTAssertTrue(hideInline.isHiddenForThread)
        XCTAssertFalse(hideInline.explicitlyShown)

        // Toggle back on in normal window with content -> restores inline without overlay scrim
        let showInline = CodeOverviewCardPolicy.toggle(
            isInCodeThreads: true,
            hasActiveThread: true,
            hasOverviewContent: true,
            isInspectorPresented: false,
            canvasWidth: 908,
            isHiddenForThread: true,
            isExplicitlyShown: false
        )
        XCTAssertFalse(showInline.isHiddenForThread)
        XCTAssertFalse(showInline.explicitlyShown)

        // Toggle on in narrow window -> opens floating overlay while preserving per-thread inline preference
        let showOverlay = CodeOverviewCardPolicy.toggle(
            isInCodeThreads: true,
            hasActiveThread: true,
            hasOverviewContent: true,
            isInspectorPresented: false,
            canvasWidth: 720,
            isHiddenForThread: false,
            isExplicitlyShown: false
        )
        XCTAssertFalse(showOverlay.isHiddenForThread)
        XCTAssertTrue(showOverlay.explicitlyShown)

        // Toggle off while overlay is open -> dismisses overlay, preserves per-thread inline preference
        let hideOverlay = CodeOverviewCardPolicy.toggle(
            isInCodeThreads: true,
            hasActiveThread: true,
            hasOverviewContent: true,
            isInspectorPresented: false,
            canvasWidth: 720,
            isHiddenForThread: false,
            isExplicitlyShown: true
        )
        XCTAssertFalse(hideOverlay.isHiddenForThread)
        XCTAssertFalse(hideOverlay.explicitlyShown)

        // Pressing ⌥⌘O from Staff/Team switches to Code threads and guarantees visibility
        let fromOtherTab = CodeOverviewCardPolicy.toggle(
            isInCodeThreads: false,
            hasActiveThread: true,
            hasOverviewContent: true,
            isInspectorPresented: true,
            canvasWidth: 1100,
            isHiddenForThread: false,
            isExplicitlyShown: false
        )
        XCTAssertTrue(fromOtherTab.switchToCodeThreads)
        XCTAssertTrue(fromOtherTab.explicitlyShown)

        let fromOtherTabInline = CodeOverviewCardPolicy.toggle(
            isInCodeThreads: false,
            hasActiveThread: true,
            hasOverviewContent: true,
            isInspectorPresented: false,
            canvasWidth: 908,
            isHiddenForThread: true,
            isExplicitlyShown: false
        )
        XCTAssertTrue(fromOtherTabInline.switchToCodeThreads)
        XCTAssertFalse(fromOtherTabInline.isHiddenForThread)
        XCTAssertFalse(fromOtherTabInline.explicitlyShown)
    }

    func testSideChatItemsOmitEmptyUnaskedSlotsAndKeepActiveOrDraftOnes() {
        let asked = makeSideChat(id: "side-1", title: "Why does retry back off?", updatedAt: "2026-12-12T00:12:00Z")
        let emptyEnglish = makeSideChat(id: "side-empty-en", title: "Side Chat", updatedAt: "2026-12-12T00:15:00Z")
        let emptyKorean = makeSideChat(id: "side-empty-ko", title: "사이드 챗", updatedAt: "2026-12-12T00:14:00Z")
        let drafted = makeSideChat(id: "side-draft", title: "Side Chat", updatedAt: "2026-12-12T00:13:00Z")
        let running = makeSideChat(id: "side-run", title: "Side Chat", status: "idle", updatedAt: "2026-12-12T00:16:00Z")

        let items = CodeOverviewSupport.sideChatItems(
            from: [running, emptyEnglish, emptyKorean, drafted, asked],
            openSideChatId: asked.id,
            runningThreadIds: [running.id],
            messagesByThread: [
                asked.id: [
                    makeMessage(id: "m1", threadId: asked.id, role: "user", content: "Why does retry back off?"),
                    makeMessage(id: "m2", threadId: asked.id, role: "assistant", content: "Exponential backoff starts at 2s\nand caps at 30s.")
                ]
            ],
            draftTextByThread: [
                drafted.id: "Check rate limit handling"
            ]
        )

        XCTAssertEqual(items.map(\.id), ["side-run", "side-draft", "side-1"])

        XCTAssertTrue(items[0].isRunning)
        XCTAssertFalse(items[0].canPromote)

        XCTAssertTrue(items[1].isUnasked)
        XCTAssertEqual(items[1].preview, "Check rate limit handling")
        XCTAssertFalse(items[1].canPromote)

        XCTAssertEqual(items[2].title, "Why does retry back off?")
        XCTAssertEqual(items[2].preview, "Exponential backoff starts at 2s and caps at 30s.")
        XCTAssertTrue(items[2].isOpen)
        XCTAssertTrue(items[2].canPromote)
    }

    func testPreviewTextSkipsCompactionMarkersAndAvoidsDuplicatingTitle() {
        let side = makeSideChat(id: "side-1", title: "Check auth flow")
        let items = CodeOverviewSupport.sideChatItems(
            from: [side],
            openSideChatId: nil,
            runningThreadIds: [],
            messagesByThread: [
                side.id: [
                    makeMessage(id: "m1", threadId: side.id, role: "user", content: "Check auth flow"),
                    makeMessage(id: "m2", threadId: side.id, role: "system", content: "[Conversation Summary]\nCompacted")
                ]
            ]
        )

        XCTAssertEqual(items.count, 1)
        XCTAssertNil(items[0].preview)
    }

    func testSectionListHeightClampsToContentAndRespectsWindowAndCap() {
        // Short list (1 side chat ~25pt) hugs content tightly instead of stretching to the 260pt cap
        XCTAssertEqual(
            CodeOverviewCardPolicy.resolvedSectionListHeight(
                measuredHeight: 25,
                availableHeight: 700
            ),
            25
        )

        // Expanded long list in a tall window caps cleanly at maxSectionListHeight (260pt)
        XCTAssertEqual(
            CodeOverviewCardPolicy.resolvedSectionListHeight(
                measuredHeight: 480,
                availableHeight: 700
            ),
            CodeOverviewCardPolicy.maxSectionListHeight
        )

        // Short window shrinks the upper limit below maxSectionListHeight so the card never overflows
        XCTAssertEqual(
            CodeOverviewCardPolicy.sectionListHeightLimit(availableHeight: 140),
            140
        )
        XCTAssertEqual(
            CodeOverviewCardPolicy.resolvedSectionListHeight(
                measuredHeight: 480,
                availableHeight: 140
            ),
            140
        )

        // Unbounded or unspecified proposals fall back to maxSectionListHeight while still hugging short content
        XCTAssertEqual(
            CodeOverviewCardPolicy.sectionListHeightLimit(availableHeight: nil),
            CodeOverviewCardPolicy.maxSectionListHeight
        )
        XCTAssertEqual(
            CodeOverviewCardPolicy.sectionListHeightLimit(availableHeight: .infinity),
            CodeOverviewCardPolicy.maxSectionListHeight
        )
        XCTAssertEqual(
            CodeOverviewCardPolicy.resolvedSectionListHeight(
                measuredHeight: 25,
                availableHeight: nil
            ),
            25
        )
    }

    func testPreviewTextTruncatesLongMessagesCleanly() {
        let longReply = String(repeating: "word ", count: 40)
        let preview = CodeOverviewSupport.previewText(
            for: [makeMessage(id: "m1", threadId: "side-1", role: "assistant", content: longReply)],
            maxLength: 32
        )

        XCTAssertNotNil(preview)
        XCTAssertTrue(preview?.hasSuffix("…") == true)
        XCTAssertLessThanOrEqual(preview?.count ?? 0, 32)
    }
}
