import SwiftUI
#if os(macOS)
import AppKit
#endif

// MARK: - System menus
//
// Command menus are system menus: a `Menu` on a button, or `.contextMenu` on a row. The system sizes them to their
// titles, shows the shortcuts they share with the menu bar, opens submenus as any menu does, and gives them VoiceOver
// and type-to-select. Rows a system menu can't draw (logos, limit headers, bars) and the composer's controls stay
// `MorphDropdown`; see docs/DESIGN_SYSTEM.md.

/// The … that opens a card's, a row's or a header's system menu.
struct MorphMoreMenuLabel: View {
    var iconSize: CGFloat = 13
    var side: CGFloat = 28
    var tint: Color = AnymorphColor.fgSecondary
    var cornerRadius: CGFloat = AnymorphRadius.xxl

    var body: some View {
        Image(systemName: "ellipsis")
            .font(.system(size: iconSize, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: side, height: side)
            .modifier(MorphComposerHoverPlate(cornerRadius: cornerRadius))
    }
}

extension View {
    /// Draws a `Menu`'s label as given (a … plate, a chip, a capsule) instead of the system pull-down, and names the
    /// button so the DEBUG QA harness can open the menu (`MorphNativeMenuQA`).
    func morphNativeMenuButton(name: String? = nil) -> some View {
        menuStyle(.button)
            .buttonStyle(.morphPlain)
            .menuIndicator(.hidden)
            .modifier(MorphNativeMenuName(name: name))
    }

    /// The shortcut a menu item shares with the menu bar's command, shown on its trailing edge on a Mac. Only for an
    /// item that does what the menu bar's command does: a menu item's shortcut works while its menu is closed too.
    /// iPhone and iPad leave the key to the app's commands, so the same key is not claimed twice.
    @ViewBuilder
    func morphMenuShortcut(_ key: KeyEquivalent, modifiers: EventModifiers) -> some View {
        #if os(macOS)
        keyboardShortcut(key, modifiers: modifiers)
        #else
        self
        #endif
    }
}

/// A long text's first line, cut to fit a system menu row, which doesn't wrap and widens the whole menu instead.
func morphMenuLine(_ text: String, limit: Int = 80) -> String {
    let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
    return line.count > limit ? String(line.prefix(limit - 1)) + "…" : line
}

/// Names a system menu's button on a Mac, so a shortcut (`MorphNativeMenus.open`) and the DEBUG QA harness can open
/// it; nothing elsewhere.
private struct MorphNativeMenuName: ViewModifier {
    let name: String?

    func body(content: Content) -> some View {
        #if os(macOS)
        if let name {
            content.background(MorphNativeMenuAnchor(name: name))
        } else {
            content
        }
        #else
        content
        #endif
    }
}

#if os(macOS)
// MARK: - Opening a system menu by name

/// Marks a system menu's button by name. It sits behind the button and lets its clicks through.
struct MorphNativeMenuAnchor: NSViewRepresentable {
    let name: String

    final class AnchorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        MorphNativeMenus.shared.register(view, as: name)
        return view
    }

    func updateNSView(_ view: AnchorView, context: Context) {
        MorphNativeMenus.shared.register(view, as: name)
    }
}

/// The named system menu buttons on screen. SwiftUI can't open a `Menu` from code, so a shortcut or QA run can find
/// or click a named button, as the pointer would.
@MainActor
final class MorphNativeMenus {
    static let shared = MorphNativeMenus()
    /// The buttons by name; a name can show in more than one window, as the header title menu does in a thread's own window.
    private var anchors: [String: NSHashTable<NSView>] = [:]

    func register(_ view: NSView, as name: String) {
        let views = anchors[name] ?? NSHashTable<NSView>.weakObjects()
        views.add(view)
        anchors[name] = views
    }

    /// The button named `name` on screen in `window`, or in any window when none is given.
    func button(_ name: String, in window: NSWindow?) -> NSView? {
        anchors[name]?.allObjects.first { view in
            guard let host = view.window, host.isVisible, !view.isHiddenOrHasHiddenAncestor else { return false }
            return window == nil || host === window
        }
    }

    /// Opens the menu of the button named `name` in `window` (any window when `nil`), as a click on it would. Says
    /// whether the button was there, so a caller can offer another way when it isn't.
    @discardableResult
    func open(_ name: String, in window: NSWindow? = NSApp.keyWindow) -> Bool {
        guard let view = button(name, in: window), let window = view.window else { return false }
        let frame = view.convert(view.bounds, to: nil)
        // On the next turn, so the menu doesn't start tracking inside a SwiftUI update.
        DispatchQueue.main.async {
            Self.click(at: NSPoint(x: frame.midX, y: frame.midY), in: window)
        }
        return true
    }

    /// A click at `point` in `window`. The menu it opens tracks inside this call until it closes.
    static func click(at point: NSPoint, in window: NSWindow) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(
                with: type,
                location: point,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            ) {
                window.sendEvent(event)
            }
        }
    }
}
#endif

