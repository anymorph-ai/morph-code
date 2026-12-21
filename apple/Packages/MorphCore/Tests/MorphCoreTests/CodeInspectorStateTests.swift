import XCTest
@testable import MorphCore

final class CodeInspectorStateTests: XCTestCase {
    func testScopeKeyDistinguishesNewThreadAndThreads() {
        XCTAssertEqual(CodeInspectorScopeKey.key(forThreadId: nil), "new")
        XCTAssertEqual(CodeInspectorScopeKey.key(forThreadId: ""), "new")
        XCTAssertEqual(CodeInspectorScopeKey.key(forThreadId: "th-1"), "thread:th-1")
        XCTAssertFalse(CodeInspectorScopeKey.isPersistedKey("new"))
        XCTAssertFalse(CodeInspectorScopeKey.isPersistedKey("thread:"))
        XCTAssertTrue(CodeInspectorScopeKey.isPersistedKey("thread:th-1"))
    }

    func testUnseenThreadsDefaultToClosedWithoutTabs() {
        let store = CodeInspectorThreadStore()
        XCTAssertEqual(store.state(forThreadId: nil), .default)
        XCTAssertEqual(store.state(forThreadId: "th-a"), .default)
        XCTAssertFalse(store.isPresented(forThreadId: "th-a"))
    }

    func testTabsAndVisibilityAreTrackedIndependentlyPerThread() {
        var store = CodeInspectorThreadStore()
        store.update(forThreadId: "th-a") { $0.tabs.open(.changes()) }
        store.setPresented(true, forThreadId: "th-a")

        XCTAssertEqual(store.state(forThreadId: "th-b"), .default)

        store.update(forThreadId: "th-b") { $0.tabs.open(.terminal(ordinal: 1, id: "t1")) }
        store.setPresented(true, forThreadId: "th-b")
        XCTAssertEqual(store.state(forThreadId: "th-a").tabs.tabs.map(\.id), ["changes"])
        XCTAssertEqual(store.state(forThreadId: "th-b").tabs.tabs.map(\.id), ["t1"])

        // Hiding thread B's panel keeps its tabs, the way Codex hides its tabs.
        store.setPresented(false, forThreadId: "th-b")
        XCTAssertTrue(store.isPresented(forThreadId: "th-a"))
        XCTAssertFalse(store.isPresented(forThreadId: "th-b"))
        XCTAssertEqual(store.state(forThreadId: "th-b").tabs.tabs.map(\.id), ["t1"])
        XCTAssertEqual(store.state(forThreadId: nil), .default)
    }

    func testLocateFindsATabInAnyThread() {
        var store = CodeInspectorThreadStore()
        store.update(forThreadId: "th-a") { $0.tabs.open(.browser(url: nil, ordinal: 1, id: "b1")) }
        store.update(forThreadId: "th-b") { $0.tabs.open(.terminal(ordinal: 1, id: "t1")) }
        let found = store.locate(tabId: "b1")
        XCTAssertEqual(found?.key, "thread:th-a")
        XCTAssertEqual(found?.tab.kind, .browser)
        XCTAssertNil(store.locate(tabId: "nope"))
    }

    func testMigrateNewThreadTransfersStateAndResetsNewSlot() {
        var store = CodeInspectorThreadStore()
        store.update(forThreadId: nil) { $0.tabs.open(.terminal(ordinal: 1, id: "t1")) }
        store.setPresented(true, forThreadId: nil)

        store.migrateNewThread(to: "th-created")

        XCTAssertTrue(store.isPresented(forThreadId: "th-created"))
        XCTAssertEqual(store.state(forThreadId: "th-created").tabs.tabs.map(\.id), ["t1"])
        XCTAssertEqual(store.state(forThreadId: nil), .default)
    }

    func testRestoreFailedDraftThreadMovesStateBackToNewSlot() {
        var store = CodeInspectorThreadStore()
        store.update(forThreadId: nil) { $0.tabs.open(.changes()) }
        store.setPresented(true, forThreadId: nil)

        store.migrateNewThread(to: "th-temp")
        store.restoreFailedDraftThread(from: "th-temp")

        XCTAssertTrue(store.isPresented(forThreadId: nil))
        XCTAssertEqual(store.state(forThreadId: nil).tabs.tabs.map(\.id), ["changes"])
        XCTAssertEqual(store.state(forThreadId: "th-temp"), .default)
    }

    func testRemoveAndClearResetStoredState() {
        var store = CodeInspectorThreadStore()
        store.update(forThreadId: "th-a") { $0.tabs.open(.files()) }
        store.setPresented(true, forThreadId: "th-a")
        store.update(forThreadId: nil) { $0.tabs.open(.changes()) }
        store.setPresented(true, forThreadId: nil)

        store.remove(forThreadId: "th-a")
        XCTAssertEqual(store.state(forThreadId: "th-a"), .default)
        XCTAssertTrue(store.isPresented(forThreadId: nil))

        store.clearNewThread()
        XCTAssertFalse(store.isPresented(forThreadId: nil))

        store.setPresented(true, forThreadId: "th-b")
        store.clearAll()
        XCTAssertFalse(store.isPresented(forThreadId: "th-b"))
    }

    func testPersistenceRoundTripKeepsTabsAndDropsWhatCannotReopen() {
        var store = CodeInspectorThreadStore()
        store.update(forThreadId: "th-open") {
            $0.tabs.open(.changes())
            $0.tabs.open(.browser(url: "http://localhost:5173", ordinal: 1, id: "b1"))
            $0.tabs.setPinned(true, for: "b1")
            $0.tabs.open(.sideChat("side-1", id: "s1"))
            $0.tabs.open(.file(
                CodeInspectorFileRef(fileId: "f", name: "App.swift", path: "App.swift", source: "App.swift", line: 12, projectId: "p", threadId: "th-open", isLocal: true),
                preview: false,
                id: "f1"
            ))
            $0.tabs.open(.file(
                CodeInspectorFileRef(fileId: "inline", name: "draft.txt", path: nil, source: nil, projectId: "p", threadId: "th-open", isLocal: true),
                preview: false,
                id: "f2"
            ))
            $0.tabs.close("changes")
        }
        store.setPresented(true, forThreadId: "th-open")

        // Hidden tabs survive relaunch too.
        store.update(forThreadId: "th-hidden") { $0.tabs.open(.terminal(ordinal: 1, id: "t1")) }

        // A panel whose only tab can't reopen comes back closed.
        store.update(forThreadId: "th-inline") {
            $0.tabs.open(.file(
                CodeInspectorFileRef(fileId: "x", name: "x", path: nil, source: nil, projectId: nil, threadId: nil, isLocal: false),
                preview: false,
                id: "x1"
            ))
        }
        store.setPresented(true, forThreadId: "th-inline")

        // The new-thread screen is ephemeral.
        store.update(forThreadId: nil) { $0.tabs.open(.changes()) }
        store.setPresented(true, forThreadId: nil)

        let restored = CodeInspectorThreadStore.decodedFromPersistence(store.encodedForPersistence())

        let open = restored.state(forThreadId: "th-open")
        XCTAssertTrue(open.isPresented)
        XCTAssertEqual(open.tabs.tabs.map(\.id), ["b1", "s1", "f1"])
        XCTAssertEqual(open.tabs.activeId, "f1", "the inline file was active, so its neighbor takes over")
        XCTAssertTrue(open.tabs.tab("b1")?.isPinned == true)
        XCTAssertEqual(open.tabs.tab("b1")?.url, "http://localhost:5173")
        XCTAssertEqual(open.tabs.tab("s1")?.sideChatId, "side-1")
        XCTAssertEqual(open.tabs.tab("f1")?.file?.line, 12)
        XCTAssertTrue(open.tabs.recentlyClosed.isEmpty, "closed tabs are for this session only")

        let hidden = restored.state(forThreadId: "th-hidden")
        XCTAssertFalse(hidden.isPresented)
        XCTAssertEqual(hidden.tabs.tabs.map(\.id), ["t1"])

        XCTAssertEqual(restored.state(forThreadId: "th-inline"), .default)
        XCTAssertEqual(restored.state(forThreadId: nil), .default)
    }

    func testDecodesVersionOneSectionsAsOneTab() throws {
        let legacy = """
        {"version": 1, "entries": {
          "thread:th-open": {"state": {"isPresented": true, "section": "sideChat"}, "sequence": 3},
          "thread:th-closed": {"state": {"isPresented": false, "section": "changes"}, "sequence": 2},
          "thread:th-files": {"state": {"isPresented": true, "section": "artifacts"}, "sequence": 4},
          "thread:th-terminal": {"state": {"isPresented": true, "section": "terminal"}, "sequence": 5},
          "thread:th-preview": {"state": {"isPresented": true, "section": "preview"}, "sequence": 6},
          "thread:th-file": {"state": {"isPresented": true, "section": "file"}, "sequence": 7}
        }}
        """
        let restored = CodeInspectorThreadStore.decodedFromPersistence(Data(legacy.utf8))

        let open = restored.state(forThreadId: "th-open")
        XCTAssertTrue(open.isPresented)
        XCTAssertEqual(open.tabs.tabs.map(\.kind), [.sideChat])
        XCTAssertNil(open.tabs.active?.sideChatId)

        let closed = restored.state(forThreadId: "th-closed")
        XCTAssertEqual(closed, .default, "a hidden panel's last section was never a tab the member opened")

        XCTAssertEqual(restored.state(forThreadId: "th-files").tabs.tabs.map(\.kind), [.files])
        XCTAssertEqual(restored.state(forThreadId: "th-terminal").tabs.tabs.map(\.kind), [.terminal])
        XCTAssertEqual(restored.state(forThreadId: "th-terminal").tabs.active?.ordinal, 1)
        XCTAssertEqual(restored.state(forThreadId: "th-preview").tabs.tabs.map(\.kind), [.browser])
        XCTAssertEqual(restored.state(forThreadId: "th-file").tabs.tabs.map(\.kind), [.browser])
    }

    func testDecodesVersionTwoWithoutTheTabAnEmptyPanelUsedToOpen() throws {
        var store = CodeInspectorThreadStore()
        // Opened and hidden again: the panel made a Changes or browser tab on its own.
        store.update(forThreadId: "th-auto-changes") { $0.tabs.open(.changes()) }
        store.update(forThreadId: "th-auto-browser") { $0.tabs.open(.browser(url: nil, ordinal: 1, id: "b1")) }
        store.update(forThreadId: "th-auto-dev") {
            $0.tabs.open(.browser(url: "http://localhost:3000/", ordinal: 1, id: "b2"))
        }
        // What the member opened stays.
        store.update(forThreadId: "th-showing") { $0.tabs.open(.changes()) }
        store.setPresented(true, forThreadId: "th-showing")
        store.update(forThreadId: "th-terminal") { $0.tabs.open(.terminal(ordinal: 1, id: "t1")) }
        store.update(forThreadId: "th-files") { $0.tabs.open(.files()) }
        store.update(forThreadId: "th-two") {
            $0.tabs.open(.changes())
            $0.tabs.open(.terminal(ordinal: 1, id: "t2"))
        }

        let data = try XCTUnwrap(store.encodedForPersistence())
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 3)
        json["version"] = 2
        let versionTwo = try JSONSerialization.data(withJSONObject: json)

        let restored = CodeInspectorThreadStore.decodedFromPersistence(versionTwo)
        XCTAssertEqual(restored.state(forThreadId: "th-auto-changes"), .default)
        XCTAssertEqual(restored.state(forThreadId: "th-auto-browser"), .default)
        XCTAssertEqual(restored.state(forThreadId: "th-auto-dev"), .default)
        XCTAssertEqual(restored.state(forThreadId: "th-showing").tabs.tabs.map(\.kind), [.changes])
        XCTAssertEqual(restored.state(forThreadId: "th-terminal").tabs.tabs.map(\.id), ["t1"])
        XCTAssertEqual(restored.state(forThreadId: "th-files").tabs.tabs.map(\.kind), [.files])
        XCTAssertEqual(restored.state(forThreadId: "th-two").tabs.tabs.map(\.kind), [.changes, .terminal])

        // Version three keeps every tab as saved.
        let again = CodeInspectorThreadStore.decodedFromPersistence(data)
        XCTAssertEqual(again.state(forThreadId: "th-auto-changes").tabs.tabs.map(\.kind), [.changes])
    }

    func testAPanelOpenOnTheLauncherIsRememberedForTheSessionOnly() {
        var store = CodeInspectorThreadStore()
        store.setPresented(true, forThreadId: "th-launcher")
        XCTAssertTrue(store.isPresented(forThreadId: "th-launcher"))
        XCTAssertTrue(store.state(forThreadId: "th-launcher").tabs.isEmpty)

        // An explicit launcher tab alongside other tabs is stripped on persistence while keeping real tabs.
        store.update(forThreadId: "th-mixed") {
            $0.tabs.open(.changes())
            $0.tabs.open(.launcher())
        }
        store.setPresented(true, forThreadId: "th-mixed")

        // A panel holding only an explicit launcher tab comes back closed after relaunch.
        store.update(forThreadId: "th-only-launcher") {
            $0.tabs.open(.launcher())
        }
        store.setPresented(true, forThreadId: "th-only-launcher")

        let restored = CodeInspectorThreadStore.decodedFromPersistence(store.encodedForPersistence())
        XCTAssertEqual(restored.state(forThreadId: "th-launcher"), .default)
        XCTAssertEqual(restored.state(forThreadId: "th-only-launcher"), .default)
        XCTAssertEqual(restored.state(forThreadId: "th-mixed").tabs.tabs.map(\.kind), [.changes])
        XCTAssertEqual(restored.state(forThreadId: "th-mixed").tabs.activeId, "changes")
        XCTAssertTrue(restored.isPresented(forThreadId: "th-mixed"))
    }

    func testPersistenceEnforcesLRUMaxEntries() {
        var store = CodeInspectorThreadStore(maxPersistedEntries: 2)
        store.update(forThreadId: "th-1") { $0.tabs.open(.changes()) }
        store.update(forThreadId: "th-2") { $0.tabs.open(.changes()) }
        store.update(forThreadId: "th-3") { $0.tabs.open(.changes()) }
        // Touch th-1 so th-2 becomes the oldest.
        store.setPresented(true, forThreadId: "th-1")

        let restored = CodeInspectorThreadStore.decodedFromPersistence(store.encodedForPersistence(), maxPersistedEntries: 2)
        XCTAssertTrue(restored.isPresented(forThreadId: "th-1"))
        XCTAssertEqual(restored.state(forThreadId: "th-2"), .default)
        XCTAssertEqual(restored.state(forThreadId: "th-3").tabs.tabs.map(\.kind), [.changes])
    }

    func testDecodedFromCorruptDataReturnsEmptyStore() {
        let restored = CodeInspectorThreadStore.decodedFromPersistence(Data("not-json".utf8))
        XCTAssertEqual(restored.state(forThreadId: "th-any"), .default)
    }

    // MARK: Layout

    func testLayoutCyclesSplitFullHidden() {
        var layout = CodeInspectorLayoutState(layout: .split, isPresented: true)
        layout = layout.cycled()
        XCTAssertEqual(layout, CodeInspectorLayoutState(layout: .full, isPresented: true))
        layout = layout.cycled()
        XCTAssertEqual(layout, CodeInspectorLayoutState(layout: .split, isPresented: false))
        layout = layout.cycled()
        XCTAssertEqual(layout, CodeInspectorLayoutState(layout: .split, isPresented: true))
        // Chat showing in full view: the next step brings the tabs back beside the chat.
        XCTAssertEqual(
            CodeInspectorLayoutState(layout: .full, isPresented: false).cycled(),
            CodeInspectorLayoutState(layout: .split, isPresented: true)
        )
    }

    func testFullViewTogglesAndOpensThePanel() {
        XCTAssertEqual(
            CodeInspectorLayoutState(layout: .split, isPresented: false).togglingFullView(),
            CodeInspectorLayoutState(layout: .full, isPresented: true)
        )
        XCTAssertEqual(
            CodeInspectorLayoutState(layout: .full, isPresented: true).togglingFullView(),
            CodeInspectorLayoutState(layout: .split, isPresented: true)
        )
        XCTAssertEqual(
            CodeInspectorLayoutState(layout: .full, isPresented: false).togglingFullView(),
            CodeInspectorLayoutState(layout: .split, isPresented: true)
        )
    }
}
