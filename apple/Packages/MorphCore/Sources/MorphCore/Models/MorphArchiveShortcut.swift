import Foundation

/// Resolves macOS archive shortcuts (`⌘E` and legacy `⇧⌘A`) across ASCII and non-ASCII keyboard layouts
/// (such as Korean 2-Set / 3-Set IME, where `charactersIgnoringModifiers` emits Hangul jamo instead of
/// Latin letters) and across both main and detached Morph Code windows.
public enum MorphArchiveShortcut: Equatable, Sendable {
    /// Archive or unarchive the active Code thread (`⌘E` or `⇧⌘A` in main or detached Code windows).
    case codeThread
    /// Archive or restore the selected Team conversation (`⌘E` only in the main window).
    case chatRoom
    /// Key-repeat of a matched archive chord: consume without firing again.
    case swallow

    /// Physical ANSI `A` key (`kVK_ANSI_A`).
    public static let aKeyCode: UInt16 = 0
    /// Physical ANSI `E` key (`kVK_ANSI_E`).
    public static let eKeyCode: UInt16 = 14

    public enum WindowKind: Equatable, Sendable {
        case main
        case secondaryCode
        case other
    }

    public struct Context: Equatable, Sendable {
        public var windowKind: WindowKind
        public var hasBlockingOverlayOrSheet: Bool
        public var isCodeMode: Bool
        public var isCodeThreadViewActive: Bool
        public var hasSelectedCodeThread: Bool
        public var isChatActive: Bool
        public var hasSelectedChatRoom: Bool
        public var isSecondaryCodeRenaming: Bool
        public var hasSecondaryCodeThread: Bool
        public var isRepeat: Bool

        public init(
            windowKind: WindowKind,
            hasBlockingOverlayOrSheet: Bool = false,
            isCodeMode: Bool = false,
            isCodeThreadViewActive: Bool = false,
            hasSelectedCodeThread: Bool = false,
            isChatActive: Bool = false,
            hasSelectedChatRoom: Bool = false,
            isSecondaryCodeRenaming: Bool = false,
            hasSecondaryCodeThread: Bool = false,
            isRepeat: Bool = false
        ) {
            self.windowKind = windowKind
            self.hasBlockingOverlayOrSheet = hasBlockingOverlayOrSheet
            self.isCodeMode = isCodeMode
            self.isCodeThreadViewActive = isCodeThreadViewActive
            self.hasSelectedCodeThread = hasSelectedCodeThread
            self.isChatActive = isChatActive
            self.hasSelectedChatRoom = hasSelectedChatRoom
            self.isSecondaryCodeRenaming = isSecondaryCodeRenaming
            self.hasSecondaryCodeThread = hasSecondaryCodeThread
            self.isRepeat = isRepeat
        }
    }

    /// Classifies an app window using the same identifier rules as `MorphMacWindowPlacement`.
    public static func classifyWindow(
        identifier: String?,
        title: String,
        isPanel: Bool,
        hasAttachedSheet: Bool,
        hasSheetParent: Bool
    ) -> WindowKind {
        guard !isPanel, !hasAttachedSheet, !hasSheetParent else { return .other }
        if let raw = identifier {
            if raw.hasPrefix("code-thread") {
                return .secondaryCode
            }
            if raw == "main" || raw.hasPrefix("main-") || raw.hasPrefix("main.") {
                return .main
            }
        }
        return (title == "Morph" || title == "Morph Code") ? .main : .other
    }

    /// Matches a key event against a Command shortcut letter across logical Latin layouts
    /// (US, AZERTY, Dvorak, Dvorak-QWERTY ⌘) and non-ASCII layouts (Korean 2-Set / 3-Set, etc.).
    public static func matchesKey(
        keyCode: UInt16,
        characters: String?,
        charactersIgnoringModifiers: String?,
        expectedLetter: Character,
        expectedANSIKeyCode: UInt16
    ) -> Bool {
        let target = String(expectedLetter).lowercased()
        if charactersIgnoringModifiers?.lowercased() == target {
            return true
        }
        if characters?.lowercased() == target {
            return true
        }
        guard !containsASCIIPrintable(charactersIgnoringModifiers) else {
            return false
        }
        return keyCode == expectedANSIKeyCode
    }

    public static func resolve(
        keyCode: UInt16,
        command: Bool,
        shift: Bool,
        option: Bool,
        control: Bool,
        characters: String?,
        charactersIgnoringModifiers: String?,
        context: Context
    ) -> Self? {
        guard command, !option, !control, !context.hasBlockingOverlayOrSheet else { return nil }
        let isPrimary = !shift && matchesKey(
            keyCode: keyCode,
            characters: characters,
            charactersIgnoringModifiers: charactersIgnoringModifiers,
            expectedLetter: "e",
            expectedANSIKeyCode: eKeyCode
        )
        let isLegacy = shift && matchesKey(
            keyCode: keyCode,
            characters: characters,
            charactersIgnoringModifiers: charactersIgnoringModifiers,
            expectedLetter: "a",
            expectedANSIKeyCode: aKeyCode
        )
        guard isPrimary || isLegacy else { return nil }

        switch context.windowKind {
        case .main:
            if context.isCodeMode {
                guard context.isCodeThreadViewActive, context.hasSelectedCodeThread else { return nil }
                return context.isRepeat ? .swallow : .codeThread
            }
            guard isPrimary, context.isChatActive, context.hasSelectedChatRoom else { return nil }
            return context.isRepeat ? .swallow : .chatRoom
        case .secondaryCode:
            guard !context.isSecondaryCodeRenaming, context.hasSecondaryCodeThread else { return nil }
            return context.isRepeat ? .swallow : .codeThread
        case .other:
            return nil
        }
    }

    private static func containsASCIIPrintable(_ text: String?) -> Bool {
        guard let text, !text.isEmpty else { return false }
        return text.unicodeScalars.contains { $0.value >= 0x20 && $0.value <= 0x7E }
    }
}
