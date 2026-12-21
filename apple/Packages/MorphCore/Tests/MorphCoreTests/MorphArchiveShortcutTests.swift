import XCTest
@testable import MorphCore

final class MorphArchiveShortcutTests: XCTestCase {
    private typealias Shortcut = MorphArchiveShortcut

    private func mainCodeContext(
        isActive: Bool = true,
        hasThread: Bool = true,
        hasOverlay: Bool = false,
        isRepeat: Bool = false
    ) -> Shortcut.Context {
        .init(
            windowKind: .main,
            hasBlockingOverlayOrSheet: hasOverlay,
            isCodeMode: true,
            isCodeThreadViewActive: isActive,
            hasSelectedCodeThread: hasThread,
            isRepeat: isRepeat
        )
    }

    private func mainChatContext(
        isActive: Bool = true,
        hasRoom: Bool = true,
        hasOverlay: Bool = false,
        isRepeat: Bool = false
    ) -> Shortcut.Context {
        .init(
            windowKind: .main,
            hasBlockingOverlayOrSheet: hasOverlay,
            isCodeMode: false,
            isChatActive: isActive,
            hasSelectedChatRoom: hasRoom,
            isRepeat: isRepeat
        )
    }

    private func secondaryCodeContext(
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
            isRepeat: isRepeat
        )
    }

    func testCommandEAndLegacyShiftCommandAWorkOnEnglishLayout() {
        XCTAssertEqual(
            Shortcut.resolve(
                keyCode: Shortcut.eKeyCode,
                command: true, shift: false, option: false, control: false,
                characters: "e", charactersIgnoringModifiers: "e",
                context: mainCodeContext()
            ),
            .codeThread
        )
        XCTAssertEqual(
            Shortcut.resolve(
                keyCode: Shortcut.aKeyCode,
                command: true, shift: true, option: false, control: false,
                characters: "A", charactersIgnoringModifiers: "A",
                context: mainCodeContext()
            ),
            .codeThread
        )
        // Caps Lock produces uppercase charactersIgnoringModifiers without Shift flag.
        XCTAssertEqual(
            Shortcut.resolve(
                keyCode: Shortcut.eKeyCode,
                command: true, shift: false, option: false, control: false,
                characters: "E", charactersIgnoringModifiers: "E",
                context: mainCodeContext()
            ),
            .codeThread
        )
    }

    func testKorean2SetAnd3SetLayoutsMatchBothCommandEAndShiftCommandA() {
        // Korean 2-Set emits ㄷ for E and ㅁ for A in charactersIgnoringModifiers.
        XCTAssertEqual(
            Shortcut.resolve(
                keyCode: Shortcut.eKeyCode,
                command: true, shift: false, option: false, control: false,
                characters: "e", charactersIgnoringModifiers: "ㄷ",
                context: mainCodeContext()
            ),
            .codeThread
        )
        XCTAssertEqual(
            Shortcut.resolve(
                keyCode: Shortcut.eKeyCode,
                command: true, shift: false, option: false, control: false,
                characters: "", charactersIgnoringModifiers: "ㄷ",
                context: mainCodeContext()
            ),
            .codeThread
        )
        XCTAssertEqual(
            Shortcut.resolve(
                keyCode: Shortcut.eKeyCode,
                command: true, shift: false, option: false, control: false,
                characters: nil, charactersIgnoringModifiers: "ㄷ",
                context: mainChatContext()
            ),
            .chatRoom
        )
        XCTAssertEqual(
            Shortcut.resolve(
                keyCode: Shortcut.aKeyCode,
                command: true, shift: true, option: false, control: false,
                characters: nil, charactersIgnoringModifiers: "ㅁ",
                context: mainCodeContext()
            ),
            .codeThread
        )

        // Korean 3-Set (390/Final) emits ㅕ for E and ᆮ/ᆬ for Shift+A.
        XCTAssertEqual(
            Shortcut.resolve(
                keyCode: Shortcut.eKeyCode,
                command: true, shift: false, option: false, control: false,
                characters: nil, charactersIgnoringModifiers: "ㅕ",
                context: mainCodeContext()
            ),
            .codeThread
        )
        XCTAssertEqual(
            Shortcut.resolve(
                keyCode: Shortcut.aKeyCode,
                command: true, shift: true, option: false, control: false,
                characters: nil, charactersIgnoringModifiers: "ᆮ",
                context: mainCodeContext()
            ),
            .codeThread
        )
    }

    func testDoesNotHijackSelectAllFileTreeOrAlternateLatinLayouts() {
        // ⌘A stays Select All in both English and Korean.
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.aKeyCode,
                command: true, shift: false, option: false, control: false,
                characters: "a", charactersIgnoringModifiers: "a",
                context: mainCodeContext()
            )
        )
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.aKeyCode,
                command: true, shift: false, option: false, control: false,
                characters: "a", charactersIgnoringModifiers: "ㅁ",
                context: mainCodeContext()
            )
        )
        // ⇧⌘E stays File Tree in both English and Korean.
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.eKeyCode,
                command: true, shift: true, option: false, control: false,
                characters: "E", charactersIgnoringModifiers: "E",
                context: mainCodeContext()
            )
        )
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.eKeyCode,
                command: true, shift: true, option: false, control: false,
                characters: "e", charactersIgnoringModifiers: "ㄸ",
                context: mainCodeContext()
            )
        )
        // Dvorak ⌘. sits on physical keyCode 14 and must not archive.
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.eKeyCode,
                command: true, shift: false, option: false, control: false,
                characters: ".", charactersIgnoringModifiers: ".",
                context: mainCodeContext()
            )
        )
        // Dvorak logical ⌘E (keyCode 2) and Dvorak-QWERTY ⌘ (keyCode 14, characters == "e") both match.
        XCTAssertEqual(
            Shortcut.resolve(
                keyCode: 2,
                command: true, shift: false, option: false, control: false,
                characters: "e", charactersIgnoringModifiers: "e",
                context: mainCodeContext()
            ),
            .codeThread
        )
        XCTAssertEqual(
            Shortcut.resolve(
                keyCode: Shortcut.eKeyCode,
                command: true, shift: false, option: false, control: false,
                characters: "e", charactersIgnoringModifiers: ".",
                context: mainCodeContext()
            ),
            .codeThread
        )
        // AZERTY ⇧⌘Q sits on physical keyCode 0 and must not archive; AZERTY ⇧⌘A (keyCode 12) matches.
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.aKeyCode,
                command: true, shift: true, option: false, control: false,
                characters: "Q", charactersIgnoringModifiers: "Q",
                context: mainCodeContext()
            )
        )
        XCTAssertEqual(
            Shortcut.resolve(
                keyCode: 12,
                command: true, shift: true, option: false, control: false,
                characters: "A", charactersIgnoringModifiers: "A",
                context: mainCodeContext()
            ),
            .codeThread
        )
        // Extra modifiers never match.
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.eKeyCode,
                command: true, shift: false, option: true, control: false,
                characters: "e", charactersIgnoringModifiers: "e",
                context: mainCodeContext()
            )
        )
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.eKeyCode,
                command: true, shift: false, option: false, control: true,
                characters: "e", charactersIgnoringModifiers: "e",
                context: mainCodeContext()
            )
        )
    }

    func testTeamChatAllowsCommandEOnlyAndRespectsOverlaysAndRepeats() {
        XCTAssertEqual(
            Shortcut.resolve(
                keyCode: Shortcut.eKeyCode,
                command: true, shift: false, option: false, control: false,
                characters: "e", charactersIgnoringModifiers: "e",
                context: mainChatContext()
            ),
            .chatRoom
        )
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.aKeyCode,
                command: true, shift: true, option: false, control: false,
                characters: "A", charactersIgnoringModifiers: "A",
                context: mainChatContext()
            ),
            "⇧⌘A stays Code-only"
        )
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.eKeyCode,
                command: true, shift: false, option: false, control: false,
                characters: "e", charactersIgnoringModifiers: "e",
                context: mainChatContext(hasOverlay: true)
            )
        )
        XCTAssertEqual(
            Shortcut.resolve(
                keyCode: Shortcut.eKeyCode,
                command: true, shift: false, option: false, control: false,
                characters: "e", charactersIgnoringModifiers: "ㄷ",
                context: mainCodeContext(isRepeat: true)
            ),
            .swallow
        )
    }

    func testSecondaryCodeWindowArchivesRegardlessOfMainWindowMode() {
        XCTAssertEqual(
            Shortcut.resolve(
                keyCode: Shortcut.eKeyCode,
                command: true, shift: false, option: false, control: false,
                characters: nil, charactersIgnoringModifiers: "ㄷ",
                context: secondaryCodeContext()
            ),
            .codeThread
        )
        XCTAssertEqual(
            Shortcut.resolve(
                keyCode: Shortcut.aKeyCode,
                command: true, shift: true, option: false, control: false,
                characters: nil, charactersIgnoringModifiers: "ㅁ",
                context: secondaryCodeContext()
            ),
            .codeThread
        )
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.eKeyCode,
                command: true, shift: false, option: false, control: false,
                characters: "e", charactersIgnoringModifiers: "e",
                context: secondaryCodeContext(isRenaming: true)
            )
        )
        XCTAssertNil(
            Shortcut.resolve(
                keyCode: Shortcut.eKeyCode,
                command: true, shift: false, option: false, control: false,
                characters: "e", charactersIgnoringModifiers: "e",
                context: secondaryCodeContext(hasThread: false)
            )
        )
    }

    func testClassifyWindowHandlesMainPrefixesSecondaryAndSheets() {
        XCTAssertEqual(
            Shortcut.classifyWindow(
                identifier: "main", title: "Morph",
                isPanel: false, hasAttachedSheet: false, hasSheetParent: false
            ),
            .main
        )
        XCTAssertEqual(
            Shortcut.classifyWindow(
                identifier: "main-AppWindow-1", title: "Changed Title",
                isPanel: false, hasAttachedSheet: false, hasSheetParent: false
            ),
            .main
        )
        XCTAssertEqual(
            Shortcut.classifyWindow(
                identifier: "main.primary", title: "",
                isPanel: false, hasAttachedSheet: false, hasSheetParent: false
            ),
            .main
        )
        XCTAssertEqual(
            Shortcut.classifyWindow(
                identifier: nil, title: "Morph",
                isPanel: false, hasAttachedSheet: false, hasSheetParent: false
            ),
            .main
        )
        XCTAssertEqual(
            Shortcut.classifyWindow(
                identifier: "code-thread-AppWindow-2", title: "Fix auth",
                isPanel: false, hasAttachedSheet: false, hasSheetParent: false
            ),
            .secondaryCode
        )
        XCTAssertEqual(
            Shortcut.classifyWindow(
                identifier: "design-library", title: "Design Library",
                isPanel: false, hasAttachedSheet: false, hasSheetParent: false
            ),
            .other
        )
        XCTAssertEqual(
            Shortcut.classifyWindow(
                identifier: "main-AppWindow-1", title: "Morph",
                isPanel: false, hasAttachedSheet: true, hasSheetParent: false
            ),
            .other
        )
        XCTAssertEqual(
            Shortcut.classifyWindow(
                identifier: "code-thread-1", title: "Fix auth",
                isPanel: false, hasAttachedSheet: false, hasSheetParent: true
            ),
            .other
        )
        XCTAssertEqual(
            Shortcut.classifyWindow(
                identifier: "main", title: "Morph",
                isPanel: true, hasAttachedSheet: false, hasSheetParent: false
            ),
            .other
        )
    }
}
