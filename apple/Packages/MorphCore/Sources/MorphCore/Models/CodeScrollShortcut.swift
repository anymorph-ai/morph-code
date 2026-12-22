import Foundation

/// Resolves macOS Morph Code conversation edge-scroll shortcuts (`⌘↑` to top, `⌘↓` to bottom).
///
/// Matches physical arrow key codes so behavior is identical across ASCII and non-ASCII keyboard layouts,
/// and yields to text editing (non-empty composer, inline editors, find bar), terminal, browser tabs,
/// overlays, and full-view non-conversation inspector tabs.
public enum CodeScrollShortcut: Equatable, Sendable {
    case scrollToTop
    case scrollToBottom
    /// Key-repeat of a matched edge-scroll chord: consume without restarting the scroll animation.
    case swallow

    /// Physical up-arrow key (`kVK_UpArrow`).
    public static let upArrowKeyCode: UInt16 = 126
    /// Physical down-arrow key (`kVK_DownArrow`).
    public static let downArrowKeyCode: UInt16 = 125

    public enum FocusTarget: Equatable, Sendable {
        /// No text-editing control holds focus (e.g. window background or non-text view).
        case none
        /// Non-editable conversation text (e.g. `MorphMarkdownNSTextView` or selectable code/prose block).
        case readOnlyText
        /// Main conversation composer with no text and no active IME composition.
        case emptyMainComposer
        /// Main conversation composer with text or active IME composition: preserve caret movement.
        case activeMainComposer
        /// Any other editable text field (find bar, inline message editor, rename, rejection input, etc.).
        case otherEditableText
        /// Embedded interactive terminal (`MorphInteractiveTerminalNSView`).
        case terminal
        /// Embedded web view (`WKWebView` browser tab or inline preview).
        case webView

        var allowsConversationEdgeScroll: Bool {
            switch self {
            case .none, .readOnlyText, .emptyMainComposer:
                return true
            case .activeMainComposer, .otherEditableText, .terminal, .webView:
                return false
            }
        }
    }

    public struct Context: Equatable, Sendable {
        public var windowKind: MorphArchiveShortcut.WindowKind
        public var hasBlockingOverlayOrSheet: Bool
        public var isCodeMode: Bool
        public var isCodeThreadViewActive: Bool
        public var hasSelectedCodeThread: Bool
        /// True when the main window's inspector covers the main conversation in full view with a non-Side-Chat tab.
        public var isCoveredByNonConversationFullInspector: Bool
        public var isSecondaryCodeRenaming: Bool
        public var hasSecondaryCodeThread: Bool
        public var focusTarget: FocusTarget
        public var isRepeat: Bool

        public init(
            windowKind: MorphArchiveShortcut.WindowKind,
            hasBlockingOverlayOrSheet: Bool = false,
            isCodeMode: Bool = false,
            isCodeThreadViewActive: Bool = false,
            hasSelectedCodeThread: Bool = false,
            isCoveredByNonConversationFullInspector: Bool = false,
            isSecondaryCodeRenaming: Bool = false,
            hasSecondaryCodeThread: Bool = false,
            focusTarget: FocusTarget = .none,
            isRepeat: Bool = false
        ) {
            self.windowKind = windowKind
            self.hasBlockingOverlayOrSheet = hasBlockingOverlayOrSheet
            self.isCodeMode = isCodeMode
            self.isCodeThreadViewActive = isCodeThreadViewActive
            self.hasSelectedCodeThread = hasSelectedCodeThread
            self.isCoveredByNonConversationFullInspector = isCoveredByNonConversationFullInspector
            self.isSecondaryCodeRenaming = isSecondaryCodeRenaming
            self.hasSecondaryCodeThread = hasSecondaryCodeThread
            self.focusTarget = focusTarget
            self.isRepeat = isRepeat
        }
    }

    public static func resolve(
        keyCode: UInt16,
        command: Bool = false,
        shift: Bool = false,
        option: Bool = false,
        control: Bool = false,
        context: Context
    ) -> Self? {
        guard command, !shift, !option, !control,
              !context.hasBlockingOverlayOrSheet,
              context.focusTarget.allowsConversationEdgeScroll else {
            return nil
        }
        let action: Self
        switch keyCode {
        case upArrowKeyCode:
            action = .scrollToTop
        case downArrowKeyCode:
            action = .scrollToBottom
        default:
            return nil
        }

        switch context.windowKind {
        case .main:
            guard context.isCodeMode,
                  context.isCodeThreadViewActive,
                  context.hasSelectedCodeThread,
                  !context.isCoveredByNonConversationFullInspector else {
                return nil
            }
            return context.isRepeat ? .swallow : action
        case .secondaryCode:
            guard !context.isSecondaryCodeRenaming, context.hasSecondaryCodeThread else {
                return nil
            }
            return context.isRepeat ? .swallow : action
        case .other:
            return nil
        }
    }
}
