import XCTest
@testable import MorphCore

final class CodeScrollShortcutTests: XCTestCase {
    private typealias Shortcut = CodeScrollShortcut

    private func mainCodeContext(
        focusTarget: Shortcut.FocusTarget = .none,
        isActive: Bool = true,
        hasThread: Bool = true,
        isCoveredByFullInspector: Bool = false,
        hasOverlay: Bool = false,
        isRepeat: Bool = false
    ) -> Shortcut.Context {
        .init(
            windowKind: .main,
            hasBlockingOverlayOrSheet: hasOverlay,
            isCodeMode: true,
            isCodeThreadViewActive: isActive,
            hasSelectedCodeThread: hasThread,
            isCoveredByNonConversationFullInspector: isCoveredByFullInspector,
            focusTarget: focusTarget,
            isRepeat: isRepeat
        )
    }

    private func secondaryCodeContext(
        focusTarget: Shortcut.FocusTarget = .none,
        hasThread: Bool = true,
        isRenaming: Bool = false,
        hasOverlay: Bool = false,
        isRepeat: Bool = false
    ) -> Shortcut.Context {
        .init(
            windowKind: .secondaryCode,
            hasBlockingOverlayOrSheet: hasOverlay,
            isCodeMode: false,
            isSecondaryCodeRenaming: isRenaming,
            hasSecondaryCodeThread: hasThread,
            focusTarget: focusTarget,
            isRepeat: isRepeat
        )
    }

    func testCommandUpAndDownResolveInMainAndSecondaryCodeWindows() {
        for focus: Shortcut.FocusTarget in [.none, .readOnlyText, .emptyMainComposer] {
            XCTAssertEqual(
                Shortcut.resolve(
                    keyCode: Shortcut.upArrowKeyCode,
                    command: true,
                    context: mainCodeContext(focusTarget: focus)
                ),
                .scrollToTop,
                "Expected ⌘↑ to scroll to top for focus \(focus)"
            )
            XCTAssertEqual(
                Shortcut.resolve(
                    keyCode: Shortcut.downArrowKeyCode,
                    command: true,
                    context: mainCodeContext(focusTarget: focus)
                ),
                .scrollToBottom,
                "Expected ⌘↓ to scroll to bottom for focus \(focus)"
            )
            XCTAssertEqual(
                Shortcut.resolve(
                    keyCode: Shortcut.upArrowKeyCode,
                    command: true,
                    context: secondaryCodeContext(focusTarget: focus)
                ),
                .scrollToTop
            )
            XCTAssertEqual(
                Shortcut.resolve(
                    keyCode: Shortcut.downArrowKeyCode,
                    command: true,
                    context: secondaryCodeContext(focusTarget: focus)
                ),
                .scrollToBottom
            )
        }
    }

    func testYieldsToEditableTextTerminalAndWebViewFocus() {
        for blocked: Shortcut.FocusTarget in [.activeMainComposer, .otherEditableText, .terminal, .webView] {
            XCTAssertNil(
                Shortcut.resolve(
                    keyCode: Shortcut.upArrowKeyCode,
                    command: true,
                    context: mainCodeContext(focusTarget: blocked)
                ),
                "Expected ⌘↑ to pass through for focus \(blocked)"
            )
            XCTAssertNil(
                Shortcut.resolve(
                    keyCode: Shortcut.downArrowKeyCode,
                    command: true,
                    context: mainCodeContext(focusTarget: blocked)
                ),
                "Expected ⌘↓ to pass through for focus \(blocked)"
            )
            XCTAssertNil(
                Shortcut.resolve(
                    keyCode: Shortcut.upArrowKeyCode,
                    command: true,
                    context: mainCodeContext(focusTarget: blocked, isRepeat: true)
                )
            )
        }
    }

    func testPreservesShiftSelectionAndOtherModifierCombinations() {
        let context = mainCodeContext()
        // ⇧⌘↑ / ⇧⌘↓ extend text selection and must never be intercepted.
        XCTAssertNil(Shortcut.resolve(keyCode: Shortcut.upArrowKeyCode, command: true, shift: true, context: context))
        XCTAssertNil(Shortcut.resolve(keyCode: Shortcut.downArrowKeyCode, command: true, shift: true, context: context))
        // Option/Control combinations and unmodified arrows pass through.
        XCTAssertNil(Shortcut.resolve(keyCode: Shortcut.upArrowKeyCode, command: true, option: true, context: context))
        XCTAssertNil(Shortcut.resolve(keyCode: Shortcut.downArrowKeyCode, command: true, control: true, context: context))
        XCTAssertNil(Shortcut.resolve(keyCode: Shortcut.upArrowKeyCode, command: false, context: context))
        XCTAssertNil(Shortcut.resolve(keyCode: Shortcut.downArrowKeyCode, command: false, option: true, context: context))
        // Left/right arrows are unaffected.
        XCTAssertNil(Shortcut.resolve(keyCode: CodeBrowserShortcut.leftArrowKeyCode, command: true, context: context))
        XCTAssertNil(Shortcut.resolve(keyCode: CodeBrowserShortcut.rightArrowKeyCode, command: true, context: context))
    }

    func testBlocksOutsideActiveCodeConversationContext() {
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.upArrowKeyCode,
                command: true,
                context: mainCodeContext(hasOverlay: true)
            )
        )
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.upArrowKeyCode,
                command: true,
                context: mainCodeContext(isActive: false)
            )
        )
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.upArrowKeyCode,
                command: true,
                context: mainCodeContext(hasThread: false)
            )
        )
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.upArrowKeyCode,
                command: true,
                context: mainCodeContext(isCoveredByFullInspector: true)
            )
        )
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.upArrowKeyCode,
                command: true,
                context: .init(windowKind: .main, isCodeMode: false, isCodeThreadViewActive: true, hasSelectedCodeThread: true)
            )
        )
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.upArrowKeyCode,
                command: true,
                context: .init(windowKind: .other, isCodeMode: true, isCodeThreadViewActive: true, hasSelectedCodeThread: true)
            )
        )
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.downArrowKeyCode,
                command: true,
                context: secondaryCodeContext(hasThread: false)
            )
        )
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.downArrowKeyCode,
                command: true,
                context: secondaryCodeContext(isRenaming: true)
            )
        )
    }

    func testSwallowsKeyRepeatOnceMatched() {
        XCTAssertEqual(
            Shortcut.resolve(
                keyCode: Shortcut.upArrowKeyCode,
                command: true,
                context: mainCodeContext(isRepeat: true)
            ),
            .swallow
        )
        XCTAssertEqual(
            Shortcut.resolve(
                keyCode: Shortcut.downArrowKeyCode,
                command: true,
                context: secondaryCodeContext(isRepeat: true)
            ),
            .swallow
        )
    }
}
