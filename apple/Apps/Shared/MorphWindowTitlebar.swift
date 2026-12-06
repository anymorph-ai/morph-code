import MorphCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

#if os(macOS)
/// Handles standard macOS window titlebar double-click actions for `.hiddenTitleBar` windows
/// whose custom SwiftUI header bars sit over the transparent title bar.
@MainActor
public enum MorphWindowTitlebar {
    /// Performs the user's configured macOS titlebar double-click action on `window`.
    /// Does nothing while the window is in native full-screen mode.
    public static func performDoubleClick(on window: NSWindow, defaults: UserDefaults = .standard) {
        guard !window.styleMask.contains(.fullScreen) else { return }
        switch WindowTitlebarDoubleClickAction.current(defaults: defaults) {
        case .zoom:
            guard window.styleMask.contains(.resizable) else { return }
            window.performZoom(nil)
        case .minimize:
            guard window.styleMask.contains(.miniaturizable) else { return }
            window.performMiniaturize(nil)
        case .none:
            break
        }
    }
}

@MainActor
private final class MorphWeakWindowBox {
    weak var window: NSWindow?
}

/// Captures the hosting `NSWindow` without intercepting hit-testing.
private struct MorphWindowReader: NSViewRepresentable {
    let box: MorphWeakWindowBox

    final class ReaderNSView: NSView {
        var box: MorphWeakWindowBox?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            box?.window = window
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> ReaderNSView {
        let view = ReaderNSView()
        view.box = box
        return view
    }

    func updateNSView(_ nsView: ReaderNSView, context: Context) {
        nsView.box = box
        if let window = nsView.window {
            box.window = window
        }
    }
}

private struct MorphWindowTitlebarModifier: ViewModifier {
    @State private var windowBox = MorphWeakWindowBox()

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .background { MorphWindowReader(box: windowBox) }
            .gesture(WindowDragGesture())
            .simultaneousGesture(
                TapGesture(count: 2).onEnded {
                    guard let window = windowBox.window else { return }
                    MorphWindowTitlebar.performDoubleClick(on: window)
                }
            )
    }
}
#endif

extension View {
    /// Makes a custom macOS titlebar background or non-interactive title label draggable
    /// and responsive to macOS's standard titlebar double-click (zoom/fill or minimize).
    /// No-op on iOS.
    @ViewBuilder
    func morphWindowTitlebar() -> some View {
        #if os(macOS)
        modifier(MorphWindowTitlebarModifier())
        #else
        self
        #endif
    }
}
