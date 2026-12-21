import Foundation

/// The right panel's tab keys that a Mac key-down monitor routes before menus see them, as Codex binds them: ⌘W closes
/// the tab showing (and the window only once no tab shows), ⌘⌥W closes the other tabs, and ⌃Tab / ⌃⇧Tab or ⌘⇧] /
/// ⌘⇧[ move between tabs.
///
/// ⌘W and ⌘⌥W are the window's Close and Close All in the File menu, so they are matched here first; the bracket keys
/// by key code, since ⌘⇧] reads as `}` and some layouts give other characters.
public enum CodeInspectorShortcut: Equatable, Sendable {
    case closeTab
    case closeOtherTabs
    case nextTab
    case previousTab
    /// Consumed without effect: a held or double ⌘W right after the last tab closed never closes the window, and
    /// ⌘⌥W never closes every window while Morph Code shows.
    case swallow

    public static let wKeyCode: UInt16 = 13
    public static let tabKeyCode: UInt16 = 48
    public static let leftBracketKeyCode: UInt16 = 33
    public static let rightBracketKeyCode: UInt16 = 30

    public struct Context: Equatable, Sendable {
        /// The key window is the main window, in Morph Code, with no sheet over it.
        public var isCodeMainWindow: Bool
        public var isPanelPresented: Bool
        public var hasTabs: Bool
        public var isRepeat: Bool
        /// ⌘W closed the panel's last tab a moment ago.
        public var didJustClosePanel: Bool

        public init(isCodeMainWindow: Bool, isPanelPresented: Bool, hasTabs: Bool, isRepeat: Bool, didJustClosePanel: Bool) {
            self.isCodeMainWindow = isCodeMainWindow
            self.isPanelPresented = isPanelPresented
            self.hasTabs = hasTabs
            self.isRepeat = isRepeat
            self.didJustClosePanel = didJustClosePanel
        }

        var showsTabs: Bool { isCodeMainWindow && isPanelPresented && hasTabs }
        /// The panel shows, tabs or the New Tab launcher.
        var showsPanel: Bool { isCodeMainWindow && isPanelPresented }
    }

    public static func resolve(
        keyCode: UInt16,
        command: Bool = false,
        shift: Bool = false,
        option: Bool = false,
        control: Bool = false,
        context: Context
    ) -> Self? {
        switch keyCode {
        case wKeyCode where command && !shift && !control && !option:
            // On the launcher, ⌘W closes the empty New Tab and the panel with it, as Codex discards it.
            if context.showsPanel { return .closeTab }
            if context.isCodeMainWindow, context.isRepeat || context.didJustClosePanel { return .swallow }
            return nil
        case wKeyCode where command && option && !shift && !control:
            guard context.isCodeMainWindow else { return nil }
            return context.showsTabs ? .closeOtherTabs : .swallow
        case tabKeyCode where control && !command && !option:
            guard context.showsTabs else { return nil }
            return shift ? .previousTab : .nextTab
        case rightBracketKeyCode where command && shift && !control && !option:
            return context.showsTabs ? .nextTab : nil
        case leftBracketKeyCode where command && shift && !control && !option:
            return context.showsTabs ? .previousTab : nil
        default:
            return nil
        }
    }
}

/// Codex's built-in browser keys, which apply only while a browser tab has the focus: ⌘L the address bar, ⌘R and ⌘⇧R
/// reload, ⌘← and ⌘→ go back and forward (unless a field on the page takes the caret), and ⌘⇧C copies the address.
public enum CodeBrowserShortcut: Equatable, Sendable {
    case focusAddressBar
    case reload
    case reloadIgnoringCache
    case back
    case forward
    case copyURL

    public static let lKeyCode: UInt16 = 37
    public static let rKeyCode: UInt16 = 15
    public static let cKeyCode: UInt16 = 8
    public static let leftArrowKeyCode: UInt16 = 123
    public static let rightArrowKeyCode: UInt16 = 124

    public static func resolve(
        keyCode: UInt16,
        command: Bool = false,
        shift: Bool = false,
        option: Bool = false,
        control: Bool = false,
        isEditingText: Bool
    ) -> Self? {
        guard command, !option, !control else { return nil }
        switch keyCode {
        case lKeyCode where !shift: return .focusAddressBar
        case rKeyCode: return shift ? .reloadIgnoringCache : .reload
        case cKeyCode where shift: return .copyURL
        case leftArrowKeyCode where !shift && !isEditingText: return .back
        case rightArrowKeyCode where !shift && !isEditingText: return .forward
        default: return nil
        }
    }
}
