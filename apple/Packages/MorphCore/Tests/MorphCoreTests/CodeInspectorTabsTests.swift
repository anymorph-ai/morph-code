import XCTest
@testable import MorphCore

final class CodeInspectorTabsTests: XCTestCase {
    private func fileRef(_ id: String, line: Int? = nil, source: String? = "src/\(UUID().uuidString)") -> CodeInspectorFileRef {
        CodeInspectorFileRef(
            fileId: id,
            name: id,
            path: "src/\(id)",
            source: source,
            line: line,
            projectId: "proj",
            threadId: "th",
            isLocal: true
        )
    }

    private func terminal(_ id: String, _ ordinal: Int = 1) -> CodeInspectorTab {
        .terminal(ordinal: ordinal, id: id)
    }

    // MARK: Opening

    func testOpenAppendsAndActivates() {
        var list = CodeInspectorTabList()
        list.open(.changes())
        list.open(terminal("t1"))
        XCTAssertEqual(list.tabs.map(\.id), ["changes", "t1"])
        XCTAssertEqual(list.activeId, "t1")
        XCTAssertEqual(list.active?.kind, .terminal)
    }

    func testSingletonKindsReuseTheirTab() {
        var list = CodeInspectorTabList()
        list.open(.changes())
        list.open(.files())
        let id = list.open(.changes())
        XCTAssertEqual(id, "changes")
        XCTAssertEqual(list.tabs.map(\.kind), [.changes, .files])
        XCTAssertEqual(list.activeId, "changes")
    }

    func testTerminalsAndBrowsersOpenAsManyTabsAsAsked() {
        var list = CodeInspectorTabList()
        list.open(terminal("t1", 1))
        list.open(terminal("t2", list.nextOrdinal(for: .terminal)))
        list.open(.browser(url: "http://localhost:3000", ordinal: 1, id: "b1"))
        list.open(.browser(url: nil, ordinal: list.nextOrdinal(for: .browser), id: "b2"))
        XCTAssertEqual(list.tabs(of: .terminal).map(\.ordinal), [1, 2])
        XCTAssertEqual(list.tabs(of: .browser).map(\.ordinal), [1, 2])
        XCTAssertEqual(list.nextOrdinal(for: .terminal), 3)
    }

    func testOpenInBackgroundKeepsActiveTab() {
        var list = CodeInspectorTabList()
        list.open(.browser(url: nil, ordinal: 1, id: "b1"))
        list.open(terminal("dev"), activate: false)
        XCTAssertEqual(list.tabs.map(\.id), ["b1", "dev"])
        XCTAssertEqual(list.activeId, "b1")
    }

    func testOpenInBackgroundIntoEmptyListActivatesIt() {
        var list = CodeInspectorTabList()
        list.open(terminal("dev"), activate: false)
        XCTAssertEqual(list.activeId, "dev")
    }

    func testReopeningSameFileUpdatesLineInPlaceAndActivates() {
        var list = CodeInspectorTabList()
        list.open(.file(fileRef("a"), preview: false, id: "fa"))
        list.open(.file(fileRef("b"), preview: false, id: "fb"))
        let id = list.open(.file(fileRef("a", line: 42), preview: false, id: "fa-2"))
        XCTAssertEqual(id, "fa")
        XCTAssertEqual(list.tabs.map(\.id), ["fa", "fb"])
        XCTAssertEqual(list.tab("fa")?.file?.line, 42)
        XCTAssertEqual(list.tab("fa")?.revision, 1)
        XCTAssertEqual(list.activeId, "fa")
    }

    func testPreviewFileTabIsReplacedByTheNextPreview() {
        var list = CodeInspectorTabList()
        list.open(.changes())
        list.open(.file(fileRef("a"), preview: true, id: "fa"))
        list.open(terminal("t1"))
        list.open(.file(fileRef("b"), preview: true, id: "fb"))
        XCTAssertEqual(list.tabs.map(\.id), ["changes", "fb", "t1"])
        XCTAssertEqual(list.activeId, "fb")
        XCTAssertTrue(list.tab("fb")?.isPreview == true)
    }

    func testKeepingAPreviewTabStopsItBeingReplaced() {
        var list = CodeInspectorTabList()
        list.open(.file(fileRef("a"), preview: true, id: "fa"))
        list.keep("fa")
        list.open(.file(fileRef("b"), preview: true, id: "fb"))
        XCTAssertEqual(list.tabs.map(\.id), ["fa", "fb"])
        XCTAssertFalse(list.tab("fa")?.isPreview ?? true)
    }

    func testOpeningAPreviewedFileAsPermanentKeepsIt() {
        var list = CodeInspectorTabList()
        list.open(.file(fileRef("a"), preview: true, id: "fa"))
        list.open(.file(fileRef("a"), preview: false, id: "fa-again"))
        XCTAssertFalse(list.tab("fa")?.isPreview ?? true)
    }

    func testFileTabsPastTheLimitDropTheLeastRecentlyShownFile() {
        var list = CodeInspectorTabList()
        list.open(terminal("t1"))
        for index in 0..<CodeInspectorTabList.fileLimit {
            list.open(.file(fileRef("f\(index)"), preview: false, id: "f\(index)"))
        }
        list.activate("f0")
        list.open(.file(fileRef("new"), preview: false, id: "new"))
        XCTAssertEqual(list.tabs(of: .file).count, CodeInspectorTabList.fileLimit)
        XCTAssertNotNil(list.tab("f0"))
        XCTAssertNil(list.tab("f1"))
        XCTAssertNotNil(list.tab("t1"), "only file tabs are evicted")
    }

    func testSideChatTabsAreOnePerSideChat() {
        var list = CodeInspectorTabList()
        list.open(.sideChat("side-1", id: "s1"))
        list.open(.sideChat("side-2", id: "s2"))
        let id = list.open(.sideChat("side-1", id: "s3"))
        XCTAssertEqual(id, "s1")
        XCTAssertEqual(list.tabs.map(\.id), ["s1", "s2"])
        XCTAssertEqual(list.tab(showingSideChat: "side-2")?.id, "s2")
    }

    // MARK: Closing

    func testClosingActiveTabActivatesRightNeighborThenLeft() {
        var list = CodeInspectorTabList()
        ["a", "b", "c"].forEach { list.open(terminal($0)) }
        list.activate("b")
        list.close("b")
        XCTAssertEqual(list.tabs.map(\.id), ["a", "c"])
        XCTAssertEqual(list.activeId, "c")
        list.close("c")
        XCTAssertEqual(list.activeId, "a")
        list.close("a")
        XCTAssertTrue(list.isEmpty)
        XCTAssertNil(list.activeId)
    }

    func testClosingInactiveTabKeepsActive() {
        var list = CodeInspectorTabList()
        ["a", "b", "c"].forEach { list.open(terminal($0)) }
        list.close("a")
        XCTAssertEqual(list.activeId, "c")
    }

    func testActivateIgnoresUnknownId() {
        var list = CodeInspectorTabList()
        list.open(terminal("a"))
        list.activate("zzz")
        XCTAssertEqual(list.activeId, "a")
    }

    func testCloseOthersAndToTheRightKeepPinnedTabs() {
        var list = CodeInspectorTabList()
        ["a", "b", "c", "d"].forEach { list.open(terminal($0)) }
        list.setPinned(true, for: "d")
        XCTAssertEqual(list.tabs.map(\.id), ["d", "a", "b", "c"])

        let closedRight = list.closeToRight(of: "a")
        XCTAssertEqual(closedRight.map(\.id), ["b", "c"])
        XCTAssertEqual(list.tabs.map(\.id), ["d", "a"])

        list.open(terminal("e"))
        let closedOthers = list.closeOthers(keeping: "e")
        XCTAssertEqual(closedOthers.map(\.id), ["a"])
        XCTAssertEqual(list.tabs.map(\.id), ["d", "e"])
        XCTAssertEqual(list.activeId, "e")

        list.closeAll()
        XCTAssertEqual(list.tabs.map(\.id), ["d"], "close all leaves pinned tabs")
    }

    func testCloseWhereRemovesMatchingTabs() {
        var list = CodeInspectorTabList()
        list.open(.sideChat("side-1", id: "s1"))
        list.open(terminal("t1"))
        let closed = list.closeAll(where: { $0.sideChatId == "side-1" })
        XCTAssertEqual(closed.map(\.id), ["s1"])
        XCTAssertEqual(list.tabs.map(\.id), ["t1"])
    }

    // MARK: Reopening

    func testReopenClosedRestoresTabAtItsPlaceNewestFirst() {
        var list = CodeInspectorTabList()
        ["a", "b", "c"].forEach { list.open(terminal($0)) }
        list.close("b")
        list.close("a")
        XCTAssertEqual(list.reopenClosed()?.id, "a")
        XCTAssertEqual(list.tabs.map(\.id), ["a", "c"])
        XCTAssertEqual(list.activeId, "a")
        XCTAssertEqual(list.reopenClosed()?.id, "b")
        XCTAssertEqual(list.tabs.map(\.id), ["a", "b", "c"])
        XCTAssertNil(list.reopenClosed())
    }

    func testReopeningAClosedSingletonThatIsOpenAgainJustActivatesIt() {
        var list = CodeInspectorTabList()
        list.open(.changes())
        list.open(terminal("t1"))
        list.close("changes")
        list.open(.changes())
        list.activate("t1")
        XCTAssertEqual(list.reopenClosed()?.id, "changes")
        XCTAssertEqual(list.tabs.map(\.id), ["t1", "changes"])
        XCTAssertEqual(list.activeId, "changes")
    }

    func testClosedStackIsBounded() {
        var list = CodeInspectorTabList()
        for index in 0..<(CodeInspectorTabList.closedLimit + 5) {
            list.open(terminal("t\(index)"))
            list.close("t\(index)")
        }
        XCTAssertEqual(list.recentlyClosed.count, CodeInspectorTabList.closedLimit)
    }

    // MARK: Order, pinning, cycling

    func testMoveStaysInsideItsGroup() {
        var list = CodeInspectorTabList()
        ["a", "b", "c"].forEach { list.open(terminal($0)) }
        list.setPinned(true, for: "c")
        list.move("b", to: 0)
        XCTAssertEqual(list.tabs.map(\.id), ["c", "b", "a"], "an unpinned tab can't move before the pinned ones")
        list.move("c", to: 2)
        XCTAssertEqual(list.tabs.map(\.id), ["c", "b", "a"], "a pinned tab can't move after the unpinned ones")
        list.move("a", to: 1)
        XCTAssertEqual(list.tabs.map(\.id), ["c", "a", "b"])
    }

    func testUnpinningMovesTheTabToTheStartOfTheUnpinnedTabs() {
        var list = CodeInspectorTabList()
        ["a", "b", "c"].forEach { list.open(terminal($0)) }
        list.setPinned(true, for: "b")
        list.setPinned(true, for: "c")
        XCTAssertEqual(list.tabs.map(\.id), ["b", "c", "a"])
        list.setPinned(false, for: "b")
        XCTAssertEqual(list.tabs.map(\.id), ["c", "b", "a"])
        XCTAssertEqual(list.pinnedCount, 1)
    }

    func testPinningAPreviewKeepsIt() {
        var list = CodeInspectorTabList()
        list.open(.file(fileRef("a"), preview: true, id: "fa"))
        list.setPinned(true, for: "fa")
        XCTAssertFalse(list.tab("fa")?.isPreview ?? true)
    }

    func testSelectAdjacentWrapsAround() {
        var list = CodeInspectorTabList()
        ["a", "b", "c"].forEach { list.open(terminal($0)) }
        XCTAssertEqual(list.selectAdjacent(1), "a")
        XCTAssertEqual(list.selectAdjacent(-1), "c")
        XCTAssertEqual(list.selectAdjacent(-1), "b")
    }

    func testUpdateChangesATabInPlace() {
        var list = CodeInspectorTabList()
        list.open(.browser(url: nil, ordinal: 1, id: "b1"))
        list.update("b1") { $0.url = "http://localhost:5173"; $0.title = "Vite" }
        XCTAssertEqual(list.tab("b1")?.url, "http://localhost:5173")
        XCTAssertEqual(list.tab("b1")?.title, "Vite")
    }

    func testMostRecentFollowsWhatWasShownLast() {
        var list = CodeInspectorTabList()
        list.open(.browser(url: nil, ordinal: 1, id: "b1"))
        list.open(.browser(url: nil, ordinal: 2, id: "b2"))
        list.open(terminal("t1"))
        list.activate("b1")
        list.activate("t1")
        XCTAssertEqual(list.mostRecent(.browser)?.id, "b1")
    }

    func testLauncherKindsFollowCodexAndAntigravityOrder() {
        XCTAssertEqual(CodeInspectorTabKind.launcherKinds, [.changes, .files, .terminal, .browser, .sideChat])
        XCTAssertFalse(CodeInspectorTabKind.launcherKinds.contains(.file), "a file opens from search or a link, not empty")
        XCTAssertFalse(CodeInspectorTabKind.launcherKinds.contains(.launcher))
    }

    // MARK: Launcher tab

    func testLauncherTabIsSingletonAndReplacedInPlaceByNewTab() {
        var list = CodeInspectorTabList()
        list.open(.changes())
        let launcherId = list.open(.launcher())
        XCTAssertEqual(list.tabs.map(\.kind), [.changes, .launcher])
        XCTAssertEqual(list.activeId, launcherId)

        // Opening the launcher again reuses the existing launcher tab.
        list.activate("changes")
        let reusedId = list.open(.launcher())
        XCTAssertEqual(reusedId, launcherId)
        XCTAssertEqual(list.tabs.map(\.kind), [.changes, .launcher])
        XCTAssertEqual(list.activeId, launcherId)

        // Moving the launcher and opening a new tab replaces the launcher in place.
        list.open(terminal("t1"))
        XCTAssertEqual(list.tabs.map(\.id), ["changes", "t1"])
        XCTAssertEqual(list.activeId, "t1")

        list.open(.launcher())
        list.move("launcher", to: 1)
        XCTAssertEqual(list.tabs.map(\.id), ["changes", "launcher", "t1"])
        list.open(terminal("t2", 2))
        XCTAssertEqual(list.tabs.map(\.id), ["changes", "t2", "t1"])
        XCTAssertEqual(list.activeId, "t2")
    }

    func testSelectingExistingSingletonFromLauncherRemovesLauncherAndActivatesExisting() {
        var list = CodeInspectorTabList()
        list.open(.changes())
        list.open(terminal("t1"))
        list.open(.launcher())
        XCTAssertEqual(list.tabs.map(\.kind), [.changes, .terminal, .launcher])

        let id = list.open(.changes())
        XCTAssertEqual(id, "changes")
        XCTAssertEqual(list.tabs.map(\.kind), [.changes, .terminal])
        XCTAssertEqual(list.activeId, "changes")
    }

    func testBackgroundOpenKeepsActiveLauncherTab() {
        var list = CodeInspectorTabList()
        list.open(.changes())
        list.open(.launcher())
        list.open(terminal("dev"), activate: false)
        XCTAssertEqual(list.tabs.map(\.id), ["changes", "launcher", "dev"])
        XCTAssertEqual(list.activeId, "launcher")
    }

    func testLauncherCannotBePinnedOrRecordedInRecentlyClosed() {
        var list = CodeInspectorTabList()
        list.open(.changes())
        list.open(.launcher())
        list.setPinned(true, for: "launcher")
        XCTAssertEqual(list.tabs.map(\.id), ["changes", "launcher"])
        XCTAssertEqual(list.pinnedCount, 0)

        let closed = list.close("launcher")
        XCTAssertEqual(closed?.kind, .launcher)
        XCTAssertTrue(list.recentlyClosed.isEmpty)
        XCTAssertEqual(list.activeId, "changes")
    }

    func testReopenClosedFromActiveLauncherRemovesLauncher() {
        var list = CodeInspectorTabList()
        list.open(.changes())
        list.open(terminal("t1"))
        list.close("t1")
        list.open(.launcher())
        XCTAssertEqual(list.tabs.map(\.kind), [.changes, .launcher])

        let reopened = list.reopenClosed()
        XCTAssertEqual(reopened?.id, "t1")
        XCTAssertEqual(list.tabs.map(\.id), ["changes", "t1"])
        XCTAssertEqual(list.activeId, "t1")
    }

    func testPreviewFileOpenedFromLauncherReplacesPreviewAndDropsLauncher() {
        var list = CodeInspectorTabList()
        list.open(.changes())
        list.open(.file(fileRef("a"), preview: true, id: "fa"))
        list.open(.launcher())
        XCTAssertEqual(list.tabs.map(\.id), ["changes", "fa", "launcher"])

        list.open(.file(fileRef("b"), preview: true, id: "fb"))
        XCTAssertEqual(list.tabs.map(\.id), ["changes", "fb"])
        XCTAssertEqual(list.activeId, "fb")
    }

    func testFileRefRestorability() {
        XCTAssertTrue(fileRef("a").isRestorable)
        XCTAssertFalse(fileRef("inline", source: nil).isRestorable)
        var local = fileRef("local", source: nil)
        local.localPath = "/tmp/local.txt"
        XCTAssertTrue(local.isRestorable)
    }

    // MARK: Subagent tabs

    func testSubagentTabsDeduplicateAndAllowMultipleSideBySide() {
        var list = CodeInspectorTabList()
        XCTAssertFalse(CodeInspectorTabKind.launcherKinds.contains(.subagent))
        XCTAssertFalse(CodeInspectorTabKind.subagent.isSingleton)

        let first = list.open(.subagent(threadId: "sub-1", toolCallId: "call-1", role: "UI Profiler", title: "Profile UI", model: "agy/gemini-4-neon-high", effort: .xhigh, id: "tab-sub-1"))
        let second = list.open(.subagent(threadId: "sub-2", toolCallId: "call-2", role: "Storage Auditor", title: "Audit SQLite", id: "tab-sub-2"))
        XCTAssertEqual(list.tabs.map(\.id), [first, second])
        XCTAssertEqual(list.activeId, second)
        XCTAssertEqual(list.tab(first)?.subagentEffort, .xhigh)

        // Re-opening an already-open subagent activates its existing tab instead of creating a duplicate.
        let reopened = list.open(.subagent(threadId: "sub-1", toolCallId: "call-1", role: "UI Profiler", id: "tab-sub-dup"))
        XCTAssertEqual(reopened, first)
        XCTAssertEqual(list.tabs.count, 2)
        XCTAssertEqual(list.activeId, first)
    }

    func testSubagentTabUpgradesThreadIdWhenReopenedByToolCallId() throws {
        var list = CodeInspectorTabList()
        let tabId = list.open(.subagent(threadId: nil, toolCallId: "call-early", role: "Server Auditor", title: "Audit sync", id: "tab-early"))
        XCTAssertNil(list.tab(tabId)?.subagentThreadId)

        let upgraded = list.open(.subagent(threadId: "sub-late", toolCallId: "call-early", role: "Server Auditor", model: "claude/claude-sonnet-5-5", effort: .high, id: "tab-new"))
        XCTAssertEqual(upgraded, tabId)
        XCTAssertEqual(list.tab(tabId)?.subagentThreadId, "sub-late")
        XCTAssertEqual(list.tab(tabId)?.subagentModel, "claude/claude-sonnet-5-5")
        XCTAssertEqual(list.tab(tabId)?.subagentEffort, .high)

        let data = try JSONEncoder().encode(list)
        let decoded = try JSONDecoder().decode(CodeInspectorTabList.self, from: data)
        XCTAssertEqual(decoded.tab(tabId)?.subagentThreadId, "sub-late")
        XCTAssertEqual(decoded.tab(tabId)?.subagentToolCallId, "call-early")
        XCTAssertEqual(decoded.tab(tabId)?.subagentRole, "Server Auditor")
        XCTAssertEqual(decoded.tab(tabId)?.subagentModel, "claude/claude-sonnet-5-5")
        XCTAssertEqual(decoded.tab(tabId)?.subagentEffort, .high)
    }

    func testSubagentThreadAndTurnBlockCodableRoundTrip() throws {
        let threadJSON = """
        {
          "id": "sub-1",
          "projectId": "p1",
          "memberId": "m1",
          "parentThreadId": "parent-1",
          "parentToolCallId": "call-1",
          "subagentRole": "UI Profiler",
          "kind": "subagent",
          "title": "Profile Space UI",
          "model": "agy/gemini-4-neon-high",
          "provider": "agy",
          "executionTarget": "local",
          "status": "running",
          "unreadCount": 0,
          "createdAt": "2026-12-15T00:00:00Z",
          "updatedAt": "2026-12-15T00:00:00Z"
        }
        """
        let thread = try JSONDecoder().decode(CodeThread.self, from: Data(threadJSON.utf8))
        XCTAssertTrue(thread.isSubagent)
        XCTAssertTrue(thread.isHiddenChild)
        XCTAssertFalse(thread.isSideChat)
        XCTAssertEqual(thread.parentToolCallId, "call-1")
        XCTAssertEqual(thread.subagentRole, "UI Profiler")

        let block = CodeTurnBlock(
            id: "blk-sub-1",
            kind: "tool_call",
            title: "Profile Space UI",
            status: "running",
            toolName: "invoke_subagent",
            toolCallId: "call-1",
            toolKind: "agent",
            subagentRole: "UI Profiler",
            subagentStatus: "running",
            subagentThreadId: "sub-1",
            subagentModel: "agy/gemini-4-neon-high",
            subagentEffort: .xhigh
        )
        let encoded = try JSONEncoder().encode(block)
        let decoded = try JSONDecoder().decode(CodeTurnBlock.self, from: encoded)
        XCTAssertEqual(decoded.subagentThreadId, "sub-1")
        XCTAssertEqual(decoded.subagentModel, "agy/gemini-4-neon-high")
        XCTAssertEqual(decoded.subagentEffort, .xhigh)
    }

    func testCodeModelMenuDisplayEffortInfersAgyTierAndRespectsEffortlessModels() {
        let options = [
            CodeModelOption(id: "agy/gemini-4-neon-high", name: "Gemini 4 Neon", provider: "antigravity", detail: "", efforts: ["low", "medium", "high", "xhigh"]),
            CodeModelOption(id: "agy/gpt-oss-120b", name: "GPT OSS 120B", provider: "antigravity", detail: "", efforts: []),
            CodeModelOption(id: "claude/claude-opus-5-5", name: "Claude Opus 5.5", provider: "claude", detail: "", efforts: ["low", "medium", "high", "xhigh", "max"]),
        ]
        XCTAssertEqual(
            CodeModelMenu.displayEffort(for: "agy/gemini-4-neon-high", explicit: .xhigh, in: options),
            .xhigh
        )
        XCTAssertEqual(
            CodeModelMenu.displayEffort(for: "agy/gemini-4-neon-xhigh", explicit: nil, in: options),
            .xhigh
        )
        XCTAssertEqual(
            CodeModelMenu.displayEffort(for: "claude/claude-opus-5-5", explicit: .high, in: options),
            .high
        )
        XCTAssertNil(
            CodeModelMenu.displayEffort(for: "claude/claude-opus-5-5", explicit: nil, in: options)
        )
        XCTAssertNil(
            CodeModelMenu.displayEffort(for: "agy/gpt-oss-120b", explicit: .high, in: options)
        )
    }
}
