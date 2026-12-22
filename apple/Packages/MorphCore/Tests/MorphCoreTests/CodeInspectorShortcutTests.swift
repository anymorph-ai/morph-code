import XCTest
@testable import MorphCore

final class CodeInspectorShortcutTests: XCTestCase {
    private typealias Key = CodeInspectorShortcut

    private func context(
        main: Bool = true,
        presented: Bool = true,
        tabs: Bool = true,
        isRepeat: Bool = false,
        justClosedPanel: Bool = false
    ) -> CodeInspectorShortcut.Context {
        .init(
            isCodeMainWindow: main,
            isPanelPresented: presented,
            hasTabs: tabs,
            isRepeat: isRepeat,
            didJustClosePanel: justClosedPanel
        )
    }

    func testCommandWClosesTheTabWhileThePanelShowsTabs() {
        XCTAssertEqual(Key.resolve(keyCode: Key.wKeyCode, command: true, context: context()), .closeTab)
    }

    func testCommandWOnTheLauncherClosesThePanelNotTheWindow() {
        // Codex closes a disposable empty New tab, and the panel with it.
        XCTAssertEqual(Key.resolve(keyCode: Key.wKeyCode, command: true, context: context(tabs: false)), .closeTab)
        XCTAssertEqual(
            Key.resolve(keyCode: Key.wKeyCode, command: true, option: true, context: context(tabs: false)),
            .swallow,
            "no other tabs to close"
        )
        XCTAssertNil(Key.resolve(keyCode: Key.tabKeyCode, control: true, context: context(tabs: false)))
    }

    func testCommandWFallsThroughToTheWindowOtherwise() {
        XCTAssertNil(Key.resolve(keyCode: Key.wKeyCode, command: true, context: context(presented: false)))
        XCTAssertNil(Key.resolve(keyCode: Key.wKeyCode, command: true, context: context(main: false)))
    }

    func testCommandWNeverClosesTheWindowOnARepeatOrRightAfterTheLastTab() {
        XCTAssertEqual(
            Key.resolve(keyCode: Key.wKeyCode, command: true, context: context(presented: false, isRepeat: true)),
            .swallow
        )
        XCTAssertEqual(
            Key.resolve(keyCode: Key.wKeyCode, command: true, context: context(presented: false, justClosedPanel: true)),
            .swallow
        )
    }

    func testCommandOptionWClosesOtherTabsAndNeverClosesAllWindowsInCode() {
        XCTAssertEqual(Key.resolve(keyCode: Key.wKeyCode, command: true, option: true, context: context()), .closeOtherTabs)
        XCTAssertEqual(Key.resolve(keyCode: Key.wKeyCode, command: true, option: true, context: context(presented: false)), .swallow)
        XCTAssertNil(Key.resolve(keyCode: Key.wKeyCode, command: true, option: true, context: context(main: false)))
    }

    func testTabCyclingKeys() {
        XCTAssertEqual(Key.resolve(keyCode: Key.tabKeyCode, control: true, context: context()), .nextTab)
        XCTAssertEqual(Key.resolve(keyCode: Key.tabKeyCode, shift: true, control: true, context: context()), .previousTab)
        XCTAssertEqual(Key.resolve(keyCode: Key.rightBracketKeyCode, command: true, shift: true, context: context()), .nextTab)
        XCTAssertEqual(Key.resolve(keyCode: Key.leftBracketKeyCode, command: true, shift: true, context: context()), .previousTab)
        XCTAssertNil(Key.resolve(keyCode: Key.tabKeyCode, control: true, context: context(presented: false)))
        XCTAssertNil(Key.resolve(keyCode: Key.rightBracketKeyCode, command: true, shift: true, context: context(tabs: false)))
        XCTAssertNil(Key.resolve(keyCode: Key.tabKeyCode, context: context()), "plain Tab stays with the focused view")
    }

    func testBrowserKeysOnlyWhenTheBrowserHasFocus() {
        typealias Browser = CodeBrowserShortcut
        XCTAssertEqual(Browser.resolve(keyCode: Browser.lKeyCode, command: true, isEditingText: true), .focusAddressBar)
        XCTAssertEqual(Browser.resolve(keyCode: Browser.rKeyCode, command: true, isEditingText: false), .reload)
        XCTAssertEqual(Browser.resolve(keyCode: Browser.rKeyCode, command: true, shift: true, isEditingText: false), .reloadIgnoringCache)
        XCTAssertEqual(Browser.resolve(keyCode: Browser.cKeyCode, command: true, shift: true, isEditingText: false), .copyURL)
        XCTAssertEqual(Browser.resolve(keyCode: Browser.leftArrowKeyCode, command: true, isEditingText: false), .back)
        XCTAssertEqual(Browser.resolve(keyCode: Browser.rightArrowKeyCode, command: true, isEditingText: false), .forward)
        XCTAssertNil(
            Browser.resolve(keyCode: Browser.leftArrowKeyCode, command: true, isEditingText: true),
            "⌘← moves the caret while a field on the page is focused"
        )
        XCTAssertNil(Browser.resolve(keyCode: Browser.cKeyCode, command: true, isEditingText: false), "⌘C copies the selection")
    }
}
