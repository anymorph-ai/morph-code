import SwiftUI
#if os(macOS)
import AppKit
import MorphCore
import PDFKit
import WebKit
#endif

public enum MorphMacFocusPreserveScope: Sendable {
    /// Preserves focus while the click lands inside this container and the active editable responder
    /// belongs to the same container (e.g. `AnymorphTextField`, `MorphCodexComposer` card, Find bar).
    case enclosingResponder
    /// Preserves focus while the click lands inside this container and the active editable responder
    /// is an editable `MorphComposerNSTextView` in the same column (e.g. slash/mention popovers).
    case composerAccessory
}

extension View {
    /// Marks a container whose internal padding or accessory controls should not prematurely blur
    /// the active editable text field on macOS `.leftMouseDown`.
    @ViewBuilder
    func morphMacFocusPreserveRegion(_ scope: MorphMacFocusPreserveScope = .enclosingResponder) -> some View {
        #if os(macOS)
        background(MorphMacFocusPreserveAnchor(scope: scope))
        #else
        self
        #endif
    }
}

#if os(macOS)
private struct MorphMacFocusPreserveAnchor: NSViewRepresentable {
    let scope: MorphMacFocusPreserveScope

    final class AnchorView: NSView {
        var scope: MorphMacFocusPreserveScope = .enclosingResponder

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                MorphMacFocusPreserveRegistry.shared.register(self)
            } else {
                MorphMacFocusPreserveRegistry.shared.unregister(self)
            }
        }
    }

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.scope = scope
        MorphMacFocusPreserveRegistry.shared.register(view)
        return view
    }

    func updateNSView(_ view: AnchorView, context: Context) {
        view.scope = scope
        MorphMacFocusPreserveRegistry.shared.register(view)
    }

    static func dismantleNSView(_ view: AnchorView, coordinator: ()) {
        MorphMacFocusPreserveRegistry.shared.unregister(view)
    }
}

@MainActor
final class MorphMacFocusPreserveRegistry {
    static let shared = MorphMacFocusPreserveRegistry()

    private let anchors = NSHashTable<MorphMacFocusPreserveAnchor.AnchorView>.weakObjects()

    fileprivate func register(_ view: MorphMacFocusPreserveAnchor.AnchorView) {
        anchors.add(view)
    }

    fileprivate func unregister(_ view: MorphMacFocusPreserveAnchor.AnchorView) {
        anchors.remove(view)
    }

    func containsClick(
        at windowPoint: NSPoint,
        in window: NSWindow,
        activeOwner: NSView,
        activeResponder: NSResponder
    ) -> Bool {
        guard !activeOwner.isHiddenOrHasHiddenAncestor, activeOwner.window === window else {
            return false
        }
        // On macOS 14+ (`clipsToBounds == false`), `visibleRect` can expand to an ancestor clip view;
        // intersect with `bounds` so probe points and region matching stay within the active input itself.
        let visibleRect = activeOwner.bounds.intersection(activeOwner.visibleRect)
        guard !visibleRect.isEmpty else { return false }

        let ownerWindowRect = activeOwner.convert(visibleRect, to: nil)
        let isComposerResponder = activeResponder is MorphComposerNSTextView
        var matchedAnchor = false
        for anchor in anchors.allObjects {
            guard anchor.window === window, !anchor.isHiddenOrHasHiddenAncestor else { continue }
            let anchorWindowRect = anchor.convert(anchor.bounds, to: nil)
            guard !anchorWindowRect.isEmpty, anchorWindowRect.contains(windowPoint) else { continue }
            switch anchor.scope {
            case .enclosingResponder:
                if anchorWindowRect.insetBy(dx: -2, dy: -2).intersects(ownerWindowRect) {
                    matchedAnchor = true
                }
            case .composerAccessory:
                if isComposerResponder,
                   anchorWindowRect.minX <= ownerWindowRect.maxX,
                   anchorWindowRect.maxX >= ownerWindowRect.minX {
                    matchedAnchor = true
                }
            }
            if matchedAnchor {
                break
            }
        }
        guard matchedAnchor else {
            return false
        }

        let ownerProbePoint = activeOwner.convert(NSPoint(x: visibleRect.midX, y: visibleRect.midY), to: nil)
        return activeOwner.morphIsTopmostHitTarget(atWindowPoint: ownerProbePoint)
    }
}

/// Dismisses focus from editable macOS text inputs (`NSTextField`, `NSTextView`, field editors) when a
/// primary mouse click lands on non-focusable content outside the active input and its preserve regions.
@MainActor
final class MorphMacFocusDismissalMonitor {
    static let shared = MorphMacFocusDismissalMonitor()

    private var eventMonitor: Any?

    func installIfNeeded() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            self?.handle(event)
            return event
        }
    }

    @discardableResult
    func handle(_ event: NSEvent, assumeKeyWindow: Bool = false) -> MacFocusDismissalPolicy.Decision {
        guard event.type == .leftMouseDown,
              let window = event.window else {
            return .keepFocus
        }

        let responder = window.firstResponder
        let responderKind = Self.classifyFirstResponder(responder)
        guard responderKind == .editableTextInput else {
            return .keepFocus
        }

        let isWindowKey = assumeKeyWindow || window.isKeyWindow
        let isDropdownOpen = MorphDropdownStack.shared.isOpen
        let isNonActivatingPanel = (window as? NSPanel)?.styleMask.contains(.nonactivatingPanel) == true
        guard isWindowKey, !isDropdownOpen, !isNonActivatingPanel else {
            return .keepFocus
        }

        let hitTarget = Self.classifyHitTarget(
            at: event.locationInWindow,
            in: window,
            activeResponder: responder
        )
        let decision = MacFocusDismissalPolicy.decide(.init(
            isLeftMouseDown: true,
            isWindowKey: isWindowKey,
            isDropdownOpen: isDropdownOpen,
            isNonActivatingPanel: isNonActivatingPanel,
            firstResponder: responderKind,
            hitTarget: hitTarget
        ))
        if decision == .dismissFocus {
            window.makeFirstResponder(nil)
        }
        return decision
    }

    static func classifyFirstResponder(_ responder: NSResponder?) -> MacFocusDismissalPolicy.FirstResponderKind {
        guard let responder else { return .none }
        if let textView = responder as? NSTextView {
            return textView.isEditable ? .editableTextInput : .nonEditableText
        }
        if let textField = responder as? NSTextField {
            return textField.isEditable ? .editableTextInput : .none
        }
        if let text = responder as? NSText {
            return text.isEditable ? .editableTextInput : .nonEditableText
        }
        if responder is MorphInteractiveTerminalNSView || isInsideWebView(responder) {
            return .otherInteractive
        }
        return .none
    }

    static func activeInputOwner(for responder: NSResponder?) -> NSView? {
        if let textView = responder as? NSTextView {
            if textView.isFieldEditor, let delegateView = textView.delegate as? NSView {
                return delegateView
            }
            return textView
        }
        return responder as? NSView
    }

    private static func ownScrollView(for responder: NSResponder?) -> NSScrollView? {
        guard let textView = responder as? NSTextView,
              !textView.isFieldEditor,
              let scrollView = textView.enclosingScrollView,
              scrollView.documentView === textView else {
            return nil
        }
        return scrollView
    }

    static func classifyHitTarget(
        at windowPoint: NSPoint,
        in window: NSWindow,
        activeResponder: NSResponder?
    ) -> MacFocusDismissalPolicy.HitTargetKind {
        guard let contentView = window.contentView else { return .outsideContent }

        for buttonType: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            if let button = window.standardWindowButton(buttonType),
               !button.isHiddenOrHasHiddenAncestor,
               button.convert(button.bounds, to: nil).contains(windowPoint) {
                return .outsideContent
            }
        }

        let contentLocalPoint = contentView.convert(windowPoint, from: nil)
        guard contentView.bounds.contains(contentLocalPoint) else {
            return .outsideContent
        }

        let contentSuperviewPoint = contentView.superview?.convert(windowPoint, from: nil) ?? windowPoint
        guard let hitView = contentView.hitTest(contentSuperviewPoint) else {
            return .outsideContent
        }

        let activeOwner = activeInputOwner(for: activeResponder)
        if let activeOwner, hitView === activeOwner || hitView.isDescendant(of: activeOwner) {
            return .activeTextInput
        }
        if let responderView = activeResponder as? NSView,
           hitView === responderView || hitView.isDescendant(of: responderView) {
            return .activeTextInput
        }
        if let scrollView = ownScrollView(for: activeResponder),
           hitView === scrollView || hitView.isDescendant(of: scrollView) {
            return .activeTextInput
        }

        var candidate: NSView? = hitView
        while let current = candidate, current !== contentView {
            if let field = current as? NSTextField, field.isEditable || field.isSelectable {
                return .otherFocusableControl
            }
            if let textView = current as? NSTextView, textView.isEditable || textView.isSelectable {
                return .otherFocusableControl
            }
            if let text = current as? NSText, text.isEditable || text.isSelectable {
                return .otherFocusableControl
            }
            if current is MorphMarkdownHostView
                || current is MorphInteractiveTerminalNSView
                || current is WKWebView
                || current is PDFView {
                return .otherFocusableControl
            }
            candidate = current.superview
        }

        if let activeOwner, let activeResponder,
           MorphMacFocusPreserveRegistry.shared.containsClick(
               at: windowPoint,
               in: window,
               activeOwner: activeOwner,
               activeResponder: activeResponder
           ) {
            return .activeInputPreserveRegion
        }

        return .nonFocusableContent
    }

    private static func isInsideWebView(_ responder: NSResponder) -> Bool {
        if responder is WKWebView { return true }
        var current = responder as? NSView
        while let view = current {
            if view is WKWebView { return true }
            current = view.superview
        }
        return false
    }
}
#endif
