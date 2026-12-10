import SwiftUI
import MorphCore
import AppKit
import ObjectiveC

@main
struct MorphMacApp: App {
    @State private var appState = MorphAppState()

    init() {
        Self.preferOverlayScrollBars()
        Self.preferCrispFontRendering()
        Self.hideContextMenuRowOutline()
    }

    private static func preferCrispFontRendering() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "AppleFontSmoothing") == nil,
              defaults.object(forKey: "CGFontRenderingFontSmoothingDisabled") == nil else { return }
        var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["CGFontRenderingFontSmoothingDisabled"] = true
        arguments["AppleFontSmoothing"] = 0
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }

    private static func hideContextMenuRowOutline() {
        let selector = NSSelectorFromString("drawContextMenuHighlightForRow:")
        guard let method = class_getInstanceMethod(NSTableView.self, selector) else {
            return
        }
        let drawNothing: @convention(block) (NSTableView, Int) -> Void = { _, _ in }
        method_setImplementation(method, imp_implementationWithBlock(drawNothing))
    }

    private static func preferOverlayScrollBars() {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: "AppleShowScrollBars") != "Always" else { return }
        var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["AppleShowScrollBars"] = "WhenScrolling"
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }

    var body: some Scene {
        Window("Morph Code", id: "main") {
            MorphMainWindow(state: appState)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1220, height: 800)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button(L("Settings…")) { appState.openSettings() }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(replacing: .newItem) {
                Button(L("New Thread")) {
                    appState.startNewCodeThreadHere()
                }
                .keyboardShortcut("n", modifiers: .command)
                MorphNewCodeWindowCommand(state: appState)
                Button(L("Refresh")) {
                    Task { await appState.syncNow(userInitiated: true) }
                }
                .keyboardShortcut("r", modifiers: .command)
            }
            CommandGroup(after: .textEditing) {
                Button(L("Find in Thread")) {
                    appState.isCodeThreadFindPresented.toggle()
                }
                .keyboardShortcut("f", modifiers: .command)
            }
            CommandMenu(Text(L("Navigate"))) {
                Button(L("Command Palette")) { appState.isCommandPalettePresented = true }
                    .keyboardShortcut("k", modifiers: .command)
                Button(L("Toggle Inspector")) {
                    appState.isCodeInspectorPresented.toggle()
                }
                .keyboardShortcut("j", modifiers: .command)
                Divider()
                Button(L("Changes (Git Diff)")) {
                    appState.codeInspectorSection = .changes
                    appState.isCodeInspectorPresented = true
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                Button(L("Terminal")) {
                    appState.codeInspectorSection = .terminal
                    appState.isCodeInspectorPresented = true
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                Button(L("Web Preview")) {
                    appState.codeInspectorSection = .preview
                    appState.isCodeInspectorPresented = true
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                // ⌘⌥S as in Codex. Text selected in an answer goes along as a quote.
                Button(L("Side Chat")) {
                    appState.toggleCodeSideChat(quote: MorphMarkdownNSTextView.keyWindowSelection())
                }
                .keyboardShortcut("s", modifiers: [.command, .option])
                Divider()
                Button(L("Import CLI Sessions…")) {
                    appState.isSidebarVisible = true
                    appState.isCLISessionImportSheetPresented = true
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                Button(appState.isSidebarVisible ? L("Hide Sidebar") : L("Show Sidebar")) {
                    appState.isSidebarVisible.toggle()
                }
                .keyboardShortcut("s", modifiers: [.command, .control])
                Divider()
                Button(L("Next Thread Needing Attention")) {
                    Task { await appState.selectNextAttentionCodeThread() }
                }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                Button(L("Open Archive")) {
                    appState.isSidebarVisible = true
                    appState.isCodeArchivePresented = true
                }
                Button(
                    appState.selectedCodeThread?.isEffectivelyArchived == true
                        ? "Restore Thread from Archive"
                        : "Archive Current Thread"
                ) {
                    if let thread = appState.selectedCodeThread {
                        Task { await appState.archiveCodeThread(id: thread.id, archived: !thread.isEffectivelyArchived) }
                    }
                }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(appState.selectedCodeThread == nil)
            }
        }

        WindowGroup("Morph Code", id: "code-thread", for: String.self) { $threadId in
            MorphSecondaryCodeWindow(state: appState, threadId: $threadId)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 720, height: 760)

        MenuBarExtra {
            MorphMenuBarView(state: appState)
                .environment(\.locale, appState.effectiveLocale)
        } label: {
            let pending = appState.pendingCodeApprovalCount
            if pending > 0 {
                Label {
                    Text("\(pending)")
                } icon: {
                    Image(nsImage: MorphMenuBarIcon.image)
                }
                .labelStyle(.titleAndIcon)
            } else {
                Image(nsImage: MorphMenuBarIcon.image)
            }
        }
        .menuBarExtraStyle(.window)
    }
}

/// Template mark for the macOS menu bar (Morph character figure matching the AppIcon).
@MainActor
private enum MorphMenuBarIcon {
    static let image: NSImage = {
        let width: CGFloat = 19
        let size = NSSize(width: width, height: (width * MorphAssistantFigure.aspectRatio).rounded())
        let image = NSImage(size: size, flipped: true) { rect in
            NSColor.black.setFill()
            for shape in MorphAssistantFigure.paths(in: rect.size) {
                let bz = NSBezierPath(cgPath: shape.cgPath)
                bz.windingRule = .evenOdd
                bz.fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Morph Code"
        return image
    }()
}

private struct MorphMainWindow: View {
    @Bindable var state: MorphAppState

    var body: some View {
        MorphRootView(state: state)
            .task {
                state.showCodeAttentionInDock()
            }
    }
}

/// ⌘⇧N: opens the active thread, or a thread picker, in a second Morph Code window.
private struct MorphNewCodeWindowCommand: View {
    let state: MorphAppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(L("New Morph Code Window")) {
            if let threadId = state.selectedCodeThread?.id {
                openWindow(id: "code-thread", value: threadId)
            } else {
                openWindow(id: "code-thread")
            }
        }
        .keyboardShortcut("n", modifiers: [.command, .shift])
    }
}

/// A Morph Code thread in its own secondary window beside the main window.
struct MorphSecondaryCodeWindow: View {
    @Bindable var state: MorphAppState
    @Binding var threadId: String?
    @Environment(\.openWindow) private var openWindow

    private var thread: CodeThread? {
        guard let threadId else { return nil }
        return state.codeThreads.first { $0.id == threadId }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let thread {
                MorphCodeWorkspaceView(state: state, boundThreadId: thread.id)
            } else {
                picker
            }
        }
        .ignoresSafeArea()
        .frame(minWidth: 560, minHeight: 480)
        .background(AnymorphColor.bgBase)
        .morphDialogHost()
        .morphNotices(state)
        .preferredColorScheme(preferredScheme)
        .environment(\.locale, state.effectiveLocale)
        .navigationTitle(thread?.title ?? "Morph Code")
    }

    private var preferredScheme: ColorScheme? {
        switch state.themeMode {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Color.clear.frame(width: MorphRootView.trafficLightsWidth, height: 1)
            if let thread {
                HStack(spacing: 2) {
                    threadSwitcher(thread)
                    MorphCodeThreadActionsMenu(state: state, thread: thread, includesMainWindowActions: false)
                }
                Spacer(minLength: 8)
                MorphCodeInlineSyncIndicator(state: state, threadId: thread.id)
                Button(L("Open in Main Window")) {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                    Task { await state.selectCodeThread(thread) }
                }
                .morphPill(.secondary)
            } else {
                Text(L("Select a Thread"))
                    .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
                    .padding(.horizontal, 6)
                    .morphWindowTitlebar()
                Spacer(minLength: 8)
            }
        }
        .padding(.trailing, 10)
        .frame(height: MorphRootView.headerHeight)
        .background {
            AnymorphColor.bgBase
                .morphWindowTitlebar()
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(AnymorphColor.strokeLight).frame(height: 1)
        }
    }

    private var activeSwitcherThreads: [CodeThread] {
        state.listedCodeThreads
            .filter { $0.isActiveForTriage() && !state.isCodeScheduleRun($0) }
            .sorted { a, b in
                let sa = state.codeVisualStatus(of: a)
                let sb = state.codeVisualStatus(of: b)
                if sa != sb { return sa < sb }
                return CodeThread.newestFirst(a, b)
            }
    }

    private func threadSwitcher(_ thread: CodeThread) -> some View {
        MorphDropdown(placement: .belowLeading, width: 320, name: "secondary-thread") {
            ForEach(activeSwitcherThreads.prefix(40)) { item in
                MorphMenuItem(
                    item.title,
                    subtitle: state.codeProjects.first { $0.id == item.projectId }?.name,
                    icon: .symbol(state.codeLiveRuns[item.id] != nil ? "circle.dotted" : "text.bubble"),
                    isSelected: item.id == thread.id,
                    id: item.id
                ) {
                    threadId = item.id
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(thread.title)
                    .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgTertiary)
            }
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
        }
        .help(L("Switch thread in this window"))
        .accessibilityLabel(L("Thread %@, switch", thread.title))
    }

    private var picker: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(activeSwitcherThreads) { item in
                    let status = state.codeVisualStatus(of: item)
                    MorphSidebarRow(
                        item.title,
                        subtitle: state.codeProjects.first { $0.id == item.projectId }?.name,
                        isSelected: false,
                        action: { threadId = item.id },
                        leading: { EmptyView() },
                        trailing: {
                            if status == .running {
                                MorphRunningDots(dotSize: 2.5, spacing: 2.2)
                                    .frame(width: 14, height: 14)
                            } else if status.needsAttention {
                                MorphCodeStatusDot(status, size: 7)
                            }
                        }
                    )
                }
            }
            .padding(12)
        }
    }
}

/// Compact menu bar popover for Morph Code daemon status, running threads, and pending approvals.
private struct MorphMenuBarView: View {
    @Bindable var state: MorphAppState
    @Environment(\.openWindow) private var openWindow

    private var runningThreads: [CodeThread] {
        state.listedCodeThreads.filter { state.codeLiveRuns[$0.id] != nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                MorphAssistantMark(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Morph Code")
                        .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
                    Text(state.localBridgeOnline ? L("Local daemon connected") : L("Local daemon offline"))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                }
                Spacer()
                Circle()
                    .fill(state.localBridgeOnline ? AnymorphColor.statusDone : AnymorphColor.fgQuaternary)
                    .frame(width: 7, height: 7)
            }

            if state.pendingCodeApprovalCount > 0 {
                Button {
                    showMainWindow()
                    Task { await state.selectNextAttentionCodeThread() }
                } label: {
                    HStack {
                        Text(L("Pending approvals"))
                            .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                        Spacer()
                        MorphCountBadge(state.pendingCodeApprovalCount)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                            .fill(AnymorphColor.bgSurface)
                    )
                }
                .buttonStyle(.morphPlain)
            }

            if !runningThreads.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Running (%@)", runningThreads.count))
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                    ForEach(runningThreads.prefix(4)) { thread in
                        Button {
                            showMainWindow()
                            Task { await state.selectCodeThread(thread) }
                        } label: {
                            HStack(spacing: 6) {
                                MorphRunningDots(dotSize: 2.0, spacing: 1.8)
                                    .frame(width: 12, height: 12)
                                Text(thread.title)
                                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgPrimary)
                                    .lineLimit(1)
                                Spacer()
                            }
                            .padding(.vertical, 4)
                            .padding(.horizontal, 6)
                        }
                        .buttonStyle(.morphPlain)
                    }
                }
            }

            AnymorphDivider()

            VStack(spacing: 2) {
                menuBarAction("Open Morph Code", shortcut: nil) {
                    showMainWindow()
                }
                menuBarAction(L("New Thread"), shortcut: "⌘N") {
                    showMainWindow()
                    state.startNewCodeThreadHere()
                }
                menuBarAction(L("Settings…"), shortcut: "⌘,") {
                    showMainWindow()
                    state.openSettings()
                }
                menuBarAction("Quit Morph Code", shortcut: "⌘Q") {
                    NSApp.terminate(nil)
                }
            }
        }
        .padding(14)
        .frame(width: 268)
        .background(AnymorphColor.bgBase)
    }

    private func menuBarAction(_ title: String, shortcut: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                Spacer()
                if let shortcut {
                    Text(shortcut)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, monospaced: true)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.morphPlain)
    }

    private func showMainWindow() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}
