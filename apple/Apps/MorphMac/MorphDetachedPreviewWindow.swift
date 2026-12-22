import SwiftUI
import AppKit
import MorphCore

/// Tracks standalone Preview windows by `NSWindow` identity so keyboard shortcuts (⌘R, ⌘L, ⌘←, ⌘→, ⇧⌘C)
/// work identically when Preview is detached onto a second monitor.
@MainActor
final class MorphDetachedPreviewWindowRegistry {
    static let shared = MorphDetachedPreviewWindowRegistry()
    private var tabIdByWindowNumber: [Int: String] = [:]

    func register(window: NSWindow, tabId: String) {
        tabIdByWindowNumber[window.windowNumber] = tabId
    }

    func unregister(window: NSWindow?) {
        guard let window else { return }
        tabIdByWindowNumber.removeValue(forKey: window.windowNumber)
    }

    func tabId(for window: NSWindow) -> String? {
        tabIdByWindowNumber[window.windowNumber]
    }
}

private struct MorphDetachedPreviewWindowBridge: NSViewRepresentable {
    let tabId: String

    final class BridgeNSView: NSView {
        var tabId: String = ""
        private weak var registeredWindow: NSWindow?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil {
                MorphDetachedPreviewWindowRegistry.shared.unregister(window: registeredWindow ?? window)
                registeredWindow = nil
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            sync()
        }

        func sync() {
            if let prev = registeredWindow, prev !== window {
                MorphDetachedPreviewWindowRegistry.shared.unregister(window: prev)
                registeredWindow = nil
            }
            guard let window else { return }
            registeredWindow = window
            MorphDetachedPreviewWindowRegistry.shared.register(window: window, tabId: tabId)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> BridgeNSView {
        let view = BridgeNSView()
        view.tabId = tabId
        return view
    }

    func updateNSView(_ nsView: BridgeNSView, context: Context) {
        nsView.tabId = tabId
        nsView.sync()
    }
}

/// Standalone macOS window hosting a detached `MorphWebPreviewView` so design previews can sit on a second monitor
/// while sharing the managed multi-session preview pool and sending element picks/screenshots to the thread composer.
struct MorphDetachedPreviewWindow: View {
    @Bindable var state: MorphAppState
    @Binding var target: CodePreviewWindowTarget?
    @Environment(\.dismiss) private var dismiss

    private var project: CodeProject? {
        guard let projectId = target?.projectId else { return nil }
        return state.codeCatalogIndex.project(id: projectId)
    }

    private var thread: CodeThread? {
        guard let threadId = target?.threadId else { return nil }
        return state.codeThread(id: threadId)
    }

    private var resolvedTab: CodeInspectorTab? {
        guard let target else { return nil }
        if let existing = state.findCodeBrowserTab(tabId: target.tabId, threadId: target.threadId) {
            return existing
        }
        return CodeInspectorTab.browser(url: nil, ordinal: 1, id: target.tabId)
    }

    private var windowTitle: String {
        let prefix = L("Preview__v2")
        let session = target.flatMap { state.codePreviewSession(forProjectId: $0.projectId, threadId: $0.threadId) }
        let branch = [session?.branch, thread?.branch]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        let threadTitle = thread?.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let pageTitle = resolvedTab?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let contextLabel = [branch, (threadTitle?.isEmpty == false ? threadTitle : nil)]
            .compactMap { $0 }
            .first
        let projectName = project?.name.trimmingCharacters(in: .whitespacesAndNewlines)

        let primary = (pageTitle?.isEmpty == false ? pageTitle! : prefix)
        switch (contextLabel, projectName?.isEmpty == false ? projectName : nil) {
        case let (ctx?, proj?):
            return "\(primary) — \(ctx) · \(proj)"
        case let (ctx?, nil):
            return "\(primary) — \(ctx)"
        case let (nil, proj?):
            return "\(primary) — \(proj)"
        case (nil, nil):
            return primary
        }
    }

    var body: some View {
        Group {
            if let target, let tab = resolvedTab {
                MorphWebPreviewView(
                    state: state,
                    project: project,
                    thread: thread,
                    tab: tab,
                    isDetachedWindow: true,
                    onReattach: {
                        state.setCodePreviewTabDetached(target.tabId, target: target, detached: false)
                        dismiss()
                    }
                )
                .background {
                    MorphDetachedPreviewWindowBridge(tabId: target.tabId)
                }
                .onAppear {
                    state.setCodePreviewTabDetached(target.tabId, target: target, detached: true)
                    MorphControlShortcutMonitor.shared.installIfNeeded(state: state)
                }
                .onDisappear {
                    state.setCodePreviewTabDetached(target.tabId, target: target, detached: false)
                }
                .onChange(of: state.detachedCodePreviewTabIds.contains(target.tabId)) { _, stillDetached in
                    if !stillDetached {
                        dismiss()
                    }
                }
            } else {
                Text(L("Select a project to open Preview."))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(AnymorphColor.bgBase)
            }
        }
        .frame(minWidth: 420, minHeight: 420)
        .background(AnymorphColor.bgBase)
        .morphNotices(state)
        .environment(\.locale, state.effectiveLocale)
        .navigationTitle(windowTitle)
    }
}
