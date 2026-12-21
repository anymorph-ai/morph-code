import Foundation

/// Pure decision policy for dismissing macOS text-input focus (`window.makeFirstResponder(nil)`)
/// when a primary mouse click lands outside the active editable text control.
public enum MacFocusDismissalPolicy: Sendable {
    /// Classification of the clicked window's current `firstResponder`.
    public enum FirstResponderKind: Equatable, Sendable {
        /// Not a text input (window itself, nil, container view, button, etc.).
        case none
        /// Editable text field, field editor, or editable text view (`NSTextField` / `NSTextView` with `isEditable`).
        case editableTextInput
        /// Non-editable selectable text view (e.g. `MorphMarkdownNSTextView` selection with Quote overlay).
        case nonEditableText
        /// Interactive non-text surface (terminal, web view, etc.).
        case otherInteractive
    }

    /// Classification of the view hierarchy hit by the `.leftMouseDown` click.
    public enum HitTargetKind: Equatable, Sendable {
        /// Click landed outside `contentView` (titlebar traffic lights, window resize frame) or hit-test returned nil.
        case outsideContent
        /// Click landed inside the active text input itself, its owning `NSTextField`, or its enclosing `NSScrollView`.
        case activeTextInput
        /// Click landed inside a registered focus-preserving container belonging to the active text input
        /// (e.g. `AnymorphTextField` icon/padding box, `MorphCodexComposer` card controls, find bar controls).
        case activeInputPreserveRegion
        /// Click landed on another view that manages its own `firstResponder`
        /// (another editable/selectable `NSTextField`/`NSTextView`, `MorphMarkdownHostView`, terminal, `WKWebView`, `PDFView`).
        case otherFocusableControl
        /// Click landed on a regular SwiftUI/AppKit background, button, sidebar row, card, or scroll area
        /// that does not claim `firstResponder` on macOS.
        case nonFocusableContent
    }

    public struct Context: Equatable, Sendable {
        public var isLeftMouseDown: Bool
        public var isWindowKey: Bool
        public var isDropdownOpen: Bool
        public var isNonActivatingPanel: Bool
        public var firstResponder: FirstResponderKind
        public var hitTarget: HitTargetKind

        public init(
            isLeftMouseDown: Bool = true,
            isWindowKey: Bool = true,
            isDropdownOpen: Bool = false,
            isNonActivatingPanel: Bool = false,
            firstResponder: FirstResponderKind,
            hitTarget: HitTargetKind
        ) {
            self.isLeftMouseDown = isLeftMouseDown
            self.isWindowKey = isWindowKey
            self.isDropdownOpen = isDropdownOpen
            self.isNonActivatingPanel = isNonActivatingPanel
            self.firstResponder = firstResponder
            self.hitTarget = hitTarget
        }
    }

    public enum Decision: Equatable, Sendable {
        /// Clear `window.firstResponder` (`makeFirstResponder(nil)`) before passing the click through.
        case dismissFocus
        /// Leave `window.firstResponder` untouched.
        case keepFocus
    }

    public static func decide(_ context: Context) -> Decision {
        guard context.isLeftMouseDown,
              context.isWindowKey,
              !context.isDropdownOpen,
              !context.isNonActivatingPanel,
              context.firstResponder == .editableTextInput else {
            return .keepFocus
        }
        switch context.hitTarget {
        case .nonFocusableContent:
            return .dismissFocus
        case .outsideContent, .activeTextInput, .activeInputPreserveRegion, .otherFocusableControl:
            return .keepFocus
        }
    }
}

/// Synchronizes a SwiftUI `isFocused` binding with an AppKit `NSTextView` (`MorphComposerNSTextView`)
/// symmetrically for both programmatic focus and blur while preventing stale-update bounce.
public struct MacComposerFocusSync: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case none
        case becomeFirstResponder
        case resignFirstResponder
    }

    /// Last focus intent synchronized between SwiftUI and AppKit. Async responder blocks re-check this
    /// so a rapid flip before dispatch executes cancels the stale transition.
    public private(set) var desiredFocus: Bool = false

    /// Set when SwiftUI requests focus before the view is attached to a window.
    public private(set) var pendingFocusOnAttach: Bool = false

    public init() {}

    public mutating func reconcile(
        bindingIsFocused: Bool,
        isEnabled: Bool,
        isAttachedToWindow: Bool,
        isFirstResponder: Bool
    ) -> Action {
        if !isEnabled {
            pendingFocusOnAttach = false
            desiredFocus = false
            return isFirstResponder ? .resignFirstResponder : .none
        }

        if !isAttachedToWindow {
            pendingFocusOnAttach = bindingIsFocused
            desiredFocus = false
            return .none
        }

        if bindingIsFocused {
            if isFirstResponder {
                pendingFocusOnAttach = false
                desiredFocus = true
                return .none
            }
            if !desiredFocus || pendingFocusOnAttach {
                pendingFocusOnAttach = false
                desiredFocus = true
                return .becomeFirstResponder
            }
            return .none
        } else {
            pendingFocusOnAttach = false
            if isFirstResponder, desiredFocus {
                desiredFocus = false
                return .resignFirstResponder
            }
            desiredFocus = false
            return .none
        }
    }

    public mutating func didBecomeFirstResponder() {
        pendingFocusOnAttach = false
        desiredFocus = true
    }

    public mutating func didResignFirstResponder() {
        pendingFocusOnAttach = false
        desiredFocus = false
    }

    public mutating func didFailBecomeFirstResponder() {
        desiredFocus = false
    }
}
