import SwiftUI
import MorphCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Window-level visibility token observed only by live animation views so hiding (`⌘H`), minimizing,
/// switching Spaces, or covering a macOS window pauses every animation without invalidating outer SwiftUI shells.
@MainActor
@Observable
final class MorphWindowVisibility {
    var isVisible: Bool

    init(isVisible: Bool = true) {
        self.isVisible = isVisible
    }
}

/// Hierarchical per-pane visibility token observed only by live animation views so switching tabs, keep-alive
/// sections, or warm threads pauses parked offscreen animations without triggering SwiftUI `body` re-evaluation
/// on inactive subtrees.
@MainActor
@Observable
final class MorphTabPaneVisibility {
    @ObservationIgnored private weak var parent: MorphTabPaneVisibility?
    private var isLocallyVisible: Bool

    var isVisible: Bool {
        get { isLocallyVisible && (parent?.isVisible ?? true) }
        set {
            if isLocallyVisible != newValue {
                isLocallyVisible = newValue
            }
        }
    }

    init(isVisible: Bool, parent: MorphTabPaneVisibility? = nil) {
        self.isLocallyVisible = isVisible
        self.parent = parent
    }

    func updateParent(_ parent: MorphTabPaneVisibility?) {
        if self.parent !== parent {
            self.parent = parent
        }
    }
}

/// Non-observable reference store holding one stable `MorphTabPaneVisibility` token per keep-alive key so active
/// switches only toggle the affected tokens' `isVisible` flags.
@MainActor
final class MorphTabPaneVisibilityStore<Key: Hashable> {
    private var tokens: [Key: MorphTabPaneVisibility] = [:]

    func token(for key: Key, isActive: Bool, parent: MorphTabPaneVisibility?) -> MorphTabPaneVisibility {
        if let existing = tokens[key] {
            existing.updateParent(parent)
            return existing
        }
        let created = MorphTabPaneVisibility(isVisible: isActive, parent: parent)
        tokens[key] = created
        return created
    }

    func syncActive(_ activeKey: Key, parent: MorphTabPaneVisibility?) {
        for (key, token) in tokens {
            token.updateParent(parent)
            token.isVisible = (key == activeKey)
        }
    }

    func syncVisibility(activeKey: Key?, isContainerVisible: Bool, parent: MorphTabPaneVisibility?) {
        for (key, token) in tokens {
            token.updateParent(parent)
            token.isVisible = isContainerVisible && (key == activeKey)
        }
    }

    func prune(keeping validKeys: Set<Key>) {
        tokens = tokens.filter { validKeys.contains($0.key) }
    }
}

extension EnvironmentValues {
    @Entry var morphWindowVisibility: MorphWindowVisibility? = nil
    @Entry var morphTabPaneVisibility: MorphTabPaneVisibility? = nil
}

#if os(macOS)
extension EnvironmentValues {
    /// Allows child `NSHostingView` panes hosted inside native tab decks to open secondary Code thread windows
    /// using the main scene's `openWindow` action.
    @Entry var morphOpenCodeThreadWindow: ((String) -> Void)? = nil
}

@MainActor
private enum MorphPrimaryTabDeckEnv {
    /// Constant `OpenURLAction` shielding child `NSHostingView` panes from parent-window `openURL` churn.
    static let stableOpenURL = OpenURLAction { _ in .systemAction }
}

private struct MorphMacWindowVisibilityModifier: ViewModifier {
    @State private var visibility = MorphWindowVisibility(isVisible: true)

    func body(content: Content) -> some View {
        content
            .environment(\.morphWindowVisibility, visibility)
            .background {
                MorphMacWindowVisibilityObserver(visibility: visibility)
                    .allowsHitTesting(false)
            }
    }
}

private struct MorphMacWindowVisibilityObserver: NSViewRepresentable {
    let visibility: MorphWindowVisibility

    func makeNSView(context: Context) -> MorphMacWindowVisibilityNSView {
        MorphMacWindowVisibilityNSView(visibility: visibility)
    }

    func updateNSView(_ nsView: MorphMacWindowVisibilityNSView, context: Context) {
        nsView.attach(visibility: visibility)
    }
}

private final class MorphMacWindowVisibilityNSView: NSView {
    private var visibility: MorphWindowVisibility
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init(visibility: MorphWindowVisibility) {
        self.visibility = visibility
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        let center = NotificationCenter.default
        for observer in observers {
            center.removeObserver(observer)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func attach(visibility: MorphWindowVisibility) {
        if self.visibility !== visibility {
            self.visibility = visibility
            syncVisibility()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow !== window {
            removeObservers()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installObservers()
        syncVisibility()
    }

    private func removeObservers() {
        let center = NotificationCenter.default
        for observer in observers {
            center.removeObserver(observer)
        }
        observers.removeAll()
    }

    private func installObservers() {
        removeObservers()
        guard let window else { return }
        let center = NotificationCenter.default
        let windowNames: [NSNotification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.willMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.willCloseNotification,
        ]
        for name in windowNames {
            observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncVisibility()
                }
            })
        }
        let appNames: [NSNotification.Name] = [
            NSApplication.didHideNotification,
            NSApplication.didUnhideNotification,
        ]
        for name in appNames {
            observers.append(center.addObserver(forName: name, object: NSApp, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncVisibility()
                }
            })
        }
    }

    private func syncVisibility() {
        let isNowVisible: Bool
        if let window {
            isNowVisible = !NSApp.isHidden
                && !window.isMiniaturized
                && window.isVisible
                && window.occlusionState.contains(.visible)
        } else {
            isNowVisible = false
        }
        if visibility.isVisible != isNowVisible {
            visibility.isVisible = isNowVisible
        }
    }
}

extension View {
    /// Tracks AppKit window occlusion, miniaturization, and application hide state for descendant animation views.
    func morphObservesWindowVisibility() -> some View {
        modifier(MorphMacWindowVisibilityModifier())
    }
}
#endif
