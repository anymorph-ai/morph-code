import SwiftUI
import MorphCore
import AppKit
import ObjectiveC
import WebKit

@main
struct MorphMacApp: App {
    @NSApplicationDelegateAdaptor(MorphMacAppDelegate.self) private var appDelegate
    @State private var appState = MorphAppState()

    init() {
        NSWindow.allowsAutomaticWindowTabbing = false
        Self.preferOverlayScrollBars()
        Self.preferCrispFontRendering()
        Self.hideContextMenuRowOutline()
        AnymorphColor.installLightTextSelectionHighlight()
    }

    /// Disables CoreGraphics font-smoothing dilation unless the user set `AppleFontSmoothing` or
    /// `CGFontRenderingFontSmoothingDisabled`. Matches grayscale antialiasing (`-webkit-font-smoothing: antialiased`)
    /// so regular text on the black dark canvas stays crisp instead of blooming toward medium/semibold weight.
    private static func preferCrispFontRendering() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "AppleFontSmoothing") == nil,
              defaults.object(forKey: "CGFontRenderingFontSmoothingDisabled") == nil else { return }
        var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["CGFontRenderingFontSmoothingDisabled"] = true
        arguments["AppleFontSmoothing"] = 0
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }

    /// AppKit draws a box around a list row while its context menu is open. Morph Code's lists draw their own
    /// hover and selection, so in the sidebar the outline reads as a stray box around the row. The outline has no
    /// public switch, so its drawing method is replaced with one that draws nothing. A macOS that drops the method
    /// trips the assertion in Debug and keeps the outline in Release.
    private static func hideContextMenuRowOutline() {
        let selector = NSSelectorFromString("drawContextMenuHighlightForRow:")
        guard let method = class_getInstanceMethod(NSTableView.self, selector) else {
            assertionFailure("NSTableView no longer has drawContextMenuHighlightForRow:")
            return
        }
        let drawNothing: @convention(block) (NSTableView, Int) -> Void = { _, _ in }
        method_setImplementation(method, imp_implementationWithBlock(drawNothing))
    }

    /// Thin overlay scroll bars that show only while scrolling. Under System Settings' "Automatic",
    /// a connected mouse would otherwise give every list a wide scroll bar on a gray track. A user who picked
    /// "Always" keeps that choice.
    private static func preferOverlayScrollBars() {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: "AppleShowScrollBars") != "Always" else { return }
        var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["AppleShowScrollBars"] = "WhenScrolling"
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }

    var body: some Scene {
        // Keep `MorphMacApp.body` free of `@Observable` reads on `appState` (all dynamic menu/menubar items live in
        // dedicated child structs) so thread switches and navigation never re-evaluate the App Scene or regenerate
        // Scene-level `EnvironmentValues` (`openURL`, etc.) across all mounted windows and warm panes.
        Window("Morph Code", id: "main") {
            MorphMainWindow(state: appState)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1220, height: 800)
        .commands {
            MorphMacAppCommands(appState: appState)
        }

        // A Morph Code thread in a window of its own, beside the main window: opened from a thread's context menu
        // or ⌘⇧N. It follows its thread's conversation and live run without moving the main window's selection.
        WindowGroup("Morph Code", id: "code-thread", for: String.self) { $threadId in
            MorphSecondaryCodeWindow(state: appState, threadId: $threadId)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 720, height: 760)

        WindowGroup("Preview", id: "code-preview", for: CodePreviewWindowTarget.self) { $target in
            MorphDetachedPreviewWindow(state: appState, target: $target)
        }
        .defaultSize(width: 1120, height: 780)

        MenuBarExtra {
            MorphMenuBarView(state: appState)
                .environment(\.locale, appState.effectiveLocale)
        } label: {
            MorphMenuBarLabel(state: appState)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Isolated static menu-bar icon/badge so live run and approval count updates never invalidate `MorphMacApp.body`.
/// Live mascot motion runs inside `MorphMenuBarView` only while the popover is open.
private struct MorphMenuBarLabel: View {
    let state: MorphAppState

    var body: some View {
        let summary = state.menuBarSummary
        let icon = MorphMenuBarIcon.image(for: summary.mascotState)
        if summary.badgeCount > 0 {
            Label {
                Text("\(summary.badgeCount)")
            } icon: {
                Image(nsImage: icon)
            }
            .labelStyle(.titleAndIcon)
        } else {
            Image(nsImage: icon)
        }
    }
}

/// Isolated app menu commands so dynamic `selectedCodeThread` / `isSidebarVisible` reads live in
/// child menu views and never invalidate `MorphMacApp.body` or its Window Scene environment on thread switches.
private struct MorphMacAppCommands: Commands {
    let appState: MorphAppState

    var body: some Commands {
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
            Button(L("Sync Now")) {
                Task { await appState.syncNow(userInitiated: true) }
            }
            .keyboardShortcut("r", modifiers: .command)
        }
        CommandGroup(after: .textEditing) {
            MorphTextEditingMenuItems(appState: appState)
        }
        CommandMenu(Text(L("Navigate"))) {
            MorphNavigateMenuItems(appState: appState)
        }
        CommandMenu(Text(L("Chat"))) {
            MorphChatMenuItems(appState: appState)
        }
    }
}

private struct MorphTextEditingMenuItems: View {
    let appState: MorphAppState

    private var canStepCodeFind: Bool {
        appState.isCodeThreadFindPresented
            && !CodeThreadFind.normalizeQuery(appState.codeThreadFindQuery).isEmpty
    }

    var body: some View {
        Button(L("Find in Thread")) {
            appState.presentCodeThreadFind(selection: MorphMarkdownNSTextView.keyWindowFindSelection())
        }
        .keyboardShortcut("f", modifiers: .command)

        Button(L("Next match")) {
            appState.stepCodeThreadFind(delta: 1)
        }
        .keyboardShortcut("g", modifiers: .command)
        .disabled(!canStepCodeFind)

        Button(L("Previous match")) {
            appState.stepCodeThreadFind(delta: -1)
        }
        .keyboardShortcut("g", modifiers: [.command, .shift])
        .disabled(!canStepCodeFind)
    }
}

private struct MorphNavigateMenuItems: View {
    let appState: MorphAppState
    @FocusedValue(\.morphCodeThreadContext) private var focusedCodeContext

    private var canNavigateBack: Bool {
        focusedCodeContext?.isSecondaryWindow != true && appState.canNavigateCodeThread(.back)
    }

    private var canNavigateForward: Bool {
        focusedCodeContext?.isSecondaryWindow != true && appState.canNavigateCodeThread(.forward)
    }

    private var canStepAdjacent: Bool {
        !appState.listedCodeThreads.isEmpty
    }

    var body: some View {
        Button(L("Back")) {
            appState.navigateCodeThread(.back)
        }
        .keyboardShortcut("[", modifiers: .command)
        .disabled(!canNavigateBack)

        Button(L("Forward")) {
            appState.navigateCodeThread(.forward)
        }
        .keyboardShortcut("]", modifiers: .command)
        .disabled(!canNavigateForward)

        Divider()

        Button(L("Quick Find")) { appState.isCommandPalettePresented = true }
            .keyboardShortcut("k", modifiers: .command)

        Button(L("Toggle Detail Panel")) {
            appState.toggleCodeInspector()
        }
        .keyboardShortcut("j", modifiers: .command)

        MorphCodeTabMenuItems(appState: appState)

        // ⌥⌘O as in Antigravity's Overview panel; pairs with ⌥⌘S for Side Chat.
        Button(L("Overview")) {
            appState.toggleCodeOverview()
        }
        .keyboardShortcut("o", modifiers: [.command, .option])

        // ⌥⌘S as in Codex. Text selected in an answer goes along as a quote.
        Button(L("Side Chat")) {
            appState.toggleCodeSideChat(quote: MorphMarkdownNSTextView.keyWindowSelection())
        }
        .keyboardShortcut("s", modifiers: [.command, .option])

        Button(L("Import Local CLI Session…")) {
            // The import sheet hangs off the Morph Code sidebar, so the sidebar has to be on screen.
            appState.isSidebarVisible = true
            appState.isCLISessionImportSheetPresented = true
        }
        .keyboardShortcut("i", modifiers: [.command, .shift])

        Button(appState.isSidebarVisible ? L("Hide Sidebar__v2") : L("Show Sidebar")) {
            appState.isSidebarVisible.toggle()
        }
        .keyboardShortcut("b", modifiers: .command)

        Divider()

        Button(L("Previous Thread")) {
            Task { await appState.selectAdjacentCodeThread(delta: -1) }
        }
        .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
        .disabled(!canStepAdjacent)

        Button(L("Next Thread")) {
            Task { await appState.selectAdjacentCodeThread(delta: 1) }
        }
        .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
        .disabled(!canStepAdjacent)

        Button(L("Next Thread Needing Attention__v2")) {
            Task { await appState.selectNextAttentionCodeThread() }
        }
        .keyboardShortcut("a", modifiers: [.command, .option])

        Button(L("Open Archive")) {
            appState.isSidebarVisible = true
            appState.isCodeArchivePresented = true
        }
    }
}

/// Morph Code's right panel tabs, with Codex's keys: ⌥⌘B shows or hides the tabs, ⇧⌘B cycles split view, full view
/// and hidden tabs, ⇧⌘F goes in and out of full view, ⌃⇧G opens Changes, ⇧⌘E the file tree, ⌘P finds a file, ⌃`
/// a terminal, ⌘T a browser tab, ⇧⌘T reopens the tab closed last, and ⇧⌘] / ⇧⌘[ move between tabs. ⌘W, ⌥⌘W and
/// ⌃Tab are routed by `MorphControlShortcutMonitor`, since ⌘W and ⌥⌘W are the window's Close and Close All.
private struct MorphCodeTabMenuItems: View {
    let appState: MorphAppState

    private var hasTabsShowing: Bool {
        appState.isCodeInspectorPresented && appState.codeInspectorTabs.count > 1
    }

    var body: some View {
        Divider()
        Button(appState.isCodeInspectorPresented ? L("Hide Tabs") : L("Show Tabs")) {
            appState.toggleCodeInspector()
        }
        .keyboardShortcut("b", modifiers: [.command, .option])
        Button(L("Cycle Tab Layout")) {
            appState.cycleCodeInspectorLayout()
        }
        .keyboardShortcut("b", modifiers: [.command, .shift])
        Button(appState.isCodeInspectorFullView ? L("Exit Full View") : L("Full View")) {
            appState.toggleCodeInspectorFullView()
        }
        .keyboardShortcut("f", modifiers: [.command, .shift])
        Divider()
        Button(L("Changes (Git Diff)__v2")) {
            appState.showCodeInspectorTab(.changes)
        }
        .keyboardShortcut("g", modifiers: [.control, .shift])
        Button(L("File Tree")) {
            appState.toggleCodeFileTree()
        }
        .keyboardShortcut("e", modifiers: [.command, .shift])
        Button(L("Search Files…")) {
            appState.presentCodeFileSearch()
        }
        .keyboardShortcut("p", modifiers: .command)
        Button(L("Toggle Terminal")) {
            appState.toggleCodeTerminalShortcut()
        }
        .keyboardShortcut("`", modifiers: .control)
        Button(L("New Browser Tab")) {
            appState.openCodeBrowserTab(newTab: true)
        }
        .keyboardShortcut("t", modifiers: .command)
        Button(L("Reopen Closed Tab")) {
            appState.reopenClosedCodeInspectorTab()
        }
        .keyboardShortcut("t", modifiers: [.command, .shift])
        .disabled(!appState.canReopenClosedCodeInspectorTab)
        Button(L("Next Tab")) {
            appState.selectAdjacentCodeInspectorTab(1)
        }
        .keyboardShortcut("]", modifiers: [.command, .shift])
        .disabled(!hasTabsShowing)
        Button(L("Previous Tab")) {
            appState.selectAdjacentCodeInspectorTab(-1)
        }
        .keyboardShortcut("[", modifiers: [.command, .shift])
        .disabled(!hasTabsShowing)
        Divider()
    }
}

private extension MorphAppState {
    var isCodeThreadViewActive: Bool {
        codeDestination == .threads && !isCommandPalettePresented
            && !isCodeArchivePresented && !isSettingsPresented && !isCodeFileSearchPresented
            && codeThreadPendingRename == nil
    }
}

private struct MorphChatMenuItems: View {
    let appState: MorphAppState
    @FocusedValue(\.morphCodeThreadContext) private var focusedCodeContext

    private var isMainThreadView: Bool {
        focusedCodeContext?.isSecondaryWindow != true && appState.isCodeThreadViewActive
    }

    private var activeCodeThread: CodeThread? {
        if let ctx = focusedCodeContext {
            return ctx.thread
        }
        return appState.selectedCodeThread
    }

    private var archiveTarget: CodeThread? {
        if let context = focusedCodeContext, context.isSecondaryWindow { return context.thread }
        return appState.isCodeThreadViewActive ? appState.selectedCodeThread : nil
    }

    var body: some View {
        Button(L("Keyboard Shortcuts")) { appState.commandPaletteMode = .shortcuts }
            .keyboardShortcut("/", modifiers: .command)

        Button(L("Focus Message Input")) {
            appState.focusCodeComposer()
        }
        .keyboardShortcut("i", modifiers: [.command, .option])
        .disabled(!isMainThreadView)

        Divider()

        // Quotes the selected part of an answer into the composer, as the Quote button beside it does.
        Button(L("Quote Selection")) {
            MorphQuoteButton.shared.quote()
        }
        .keyboardShortcut("l", modifiers: .command)
        .disabled(!MorphQuoteCommandState.shared.canQuote)

        // Quotes the selected part of an answer into the open Side Chat, or a new Side Chat if none is shown.
        Button(L("Ask in Side Chat")) {
            MorphQuoteButton.shared.askInSideChat()
        }
        .keyboardShortcut("l", modifiers: [.command, .shift])
        .disabled(!MorphQuoteCommandState.shared.canAskInSideChat)

        Button(L("Voice Input")) {
            appState.voiceDictationToggleRequest &+= 1
        }
        .keyboardShortcut("d", modifiers: [.command, .shift])

        Divider()

        Button(L("Rename Thread…")) {
            if let rename = focusedCodeContext?.rename {
                rename()
            } else if let thread = activeCodeThread {
                appState.codeThreadPendingRename = thread
            }
        }
        .keyboardShortcut("r", modifiers: [.command, .option])
        .disabled(activeCodeThread == nil)

        Button(archiveTarget?.isEffectivelyArchived == true ? L("Unarchive Thread") : L("Archive Current Thread")) {
            guard !MorphOverlayKeyState.shared.isActive, NSApp.keyWindow?.sheetParent == nil,
                  let thread = archiveTarget else { return }
            Task { await appState.archiveCodeThread(id: thread.id, archived: !thread.isEffectivelyArchived) }
        }
        .keyboardShortcut("e", modifiers: .command)
        .disabled(archiveTarget == nil)

        // Opens the wake times under the header's thread menu; ↑ ↓ and Return pick one.
        // ⌥⌘S is Side Chat's, as in Codex.
        Button(L("Snooze Current Thread…")) {
            appState.openCodeThreadSnoozeMenu(for: activeCodeThread)
        }
        .keyboardShortcut("s", modifiers: [.command, .control])
        .disabled(activeCodeThread == nil || appState.codeDestination != .threads)

        Button(L("Copy Thread Link")) {
            if let thread = activeCodeThread {
                appState.copyCodeThreadDeepLink(id: thread.id)
            }
        }
        .keyboardShortcut("l", modifiers: [.command, .option])
        .disabled(activeCodeThread == nil)

        Button(L("Select Model")) {
            let request = MorphModelPickerShortcutRequest(window: NSApp.keyWindow)
            NotificationCenter.default.post(name: .morphOpenModelPickerRequested, object: request)
        }
        .keyboardShortcut("m", modifiers: [.control, .shift])

        Divider()

        Button(activeCodeThread?.isPinned == true ? L("Unpin") : L("Pin to Top")) {
            if let thread = activeCodeThread {
                Task { await appState.toggleCodeThreadPinned(id: thread.id) }
            }
        }
        .keyboardShortcut("p", modifiers: [.command, .option])
        .disabled(activeCodeThread == nil)
    }
}

/// Registers the user notification delegate before `applicationDidFinishLaunching` finishes so macOS delivers
/// Notification Center clicks both while running and on a cold launch.
@MainActor
final class MorphMacAppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // The saved theme before any window draws, so a pinned Light or Dark never opens in the system's. Later
        // changes apply from `MorphAppState.themeMode`.
        MorphAppState.savedThemeMode.applyToApplication()
        MorphWindowTitlebar.isDeferringClamp = { window in
            MorphMacWindowPlacement.shared.isRestoringLaunchPlacement(for: window)
        }
        MorphMacWindowPlacement.shared.prepareForLaunch()
        MorphNotificationManager.shared.registerDelegateIfNeeded()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MorphNotificationManager.shared.registerDelegateIfNeeded()
        MorphMacCursorHoverRecoveryMonitor.shared.installIfNeeded()
        MorphMacFocusDismissalMonitor.shared.installIfNeeded()
    }

    func applicationWillTerminate(_ notification: Notification) {
        MorphMacWindowPlacement.shared.snapshotNow(synchronize: true)
    }
}

/// Installs a single app-lifetime `.keyDown` monitor for Control-only Morph Code shortcuts (`⌃\``, `⌃⇧G`, `⌃⇧M`)
/// when a non-ASCII input source (such as Korean 2-Set IME) prevents macOS menu key-equivalent matching, for
/// `⌘Z` for Undo or Code history, and for the right panel's tab keys (`⌘W`, `⌥⌘W`, `⌃Tab`, and the browser's keys
/// while a browser tab has the focus).
@MainActor
final class MorphControlShortcutMonitor {
    static let shared = MorphControlShortcutMonitor()
    private var monitor: Any?
    private weak var state: MorphAppState?

    func installIfNeeded(state: MorphAppState) {
        self.state = state
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .otherMouseDown]) { [weak self] event in
            guard let self, let state = self.state else { return event }
            let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
            if event.type == .keyDown {
                // Fast-path plain and Shift-only typing: only Esc (53) is handled without Command/Control/Option.
                if (flags.isEmpty && event.keyCode != 53) || flags == .shift {
                    return event
                }
                if flags.contains(.command), let window = NSApp.keyWindow {
                    if Self.handleArchive(event, in: window, state: state) { return nil }
                    if flags == .command, Self.handleCodeScroll(event, in: window, state: state) { return nil }
                }
            }
            if event.type == .otherMouseDown || (flags == .command && event.keyCode == 6) {
                guard let window = NSApp.keyWindow, event.window == nil || event.window === window else { return event }
                return Self.handleHistory(event, in: window, state: state) ? nil : event
            }
            // Esc dismisses the floating Side Chats Overview overlay without interrupting a running turn.
            if flags.isEmpty, event.keyCode == 53, !state.isSettingsPresented, state.canDismissCodeOverviewOverlay {
                state.dismissCodeOverview()
                return nil
            }
            // ⇧⌘L fallback for non-editable selections outside prose (code blocks, tables, user bubbles, file previews).
            if flags == [.command, .shift],
               event.keyCode == CodeBrowserShortcut.lKeyCode,
               !MorphQuoteCommandState.shared.canAskInSideChat,
               let window = NSApp.keyWindow,
               Self.isMainWindow(window),
               let parent = state.selectedCodeThread,
               !parent.isSideChat,
               let selected = MorphMarkdownNSTextView.keyWindowNonEditableSelection() {
                Task { await state.quoteSelectionInSideChat(for: parent, quote: CodeQuote(text: selected)) }
                return nil
            }
            if let handled = self.routeCodeTabShortcut(event, flags: flags, state: state) {
                return handled ? nil : event
            }
            guard flags.contains(.control), !flags.contains(.option), !flags.contains(.command),
                  let action = MorphControlShortcutFallback.resolve(
                keyCode: event.keyCode,
                control: flags.contains(.control),
                shift: flags.contains(.shift),
                option: flags.contains(.option),
                command: flags.contains(.command),
                charactersIgnoringModifiers: event.charactersIgnoringModifiers
            ) else {
                return event
            }
            switch action {
            case .toggleTerminal:
                if !event.isARepeat {
                    state.toggleCodeTerminalShortcut()
                }
                return nil
            case .openChanges:
                state.showCodeInspectorTab(.changes)
                return nil
            case .openModelPicker:
                let request = MorphModelPickerShortcutRequest(window: NSApp.keyWindow)
                NotificationCenter.default.post(name: .morphOpenModelPickerRequested, object: request)
                return request.handled ? nil : event
            }
        }
    }

    /// AppKit can consume ⌘E before Chat sees it, and non-ASCII layouts (such as Korean 2-Set IME)
    /// report Hangul jamo in `charactersIgnoringModifiers`. Resolve both the main window and detached
    /// Code windows from live state rather than cached menu items or `@FocusedValue`.
    static func handleArchive(_ event: NSEvent, in window: NSWindow, state: MorphAppState) -> Bool {
        guard event.window == nil || event.window === window else { return false }
        let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
        guard flags.contains(.command), !flags.contains(.option), !flags.contains(.control) else { return false }
        let windowKind = Self.classifyWindow(window)
        let secondaryEntry = windowKind == .secondaryCode
            ? MorphSecondaryCodeWindowRegistry.shared.entry(for: window)
            : nil
        let secondaryThread = secondaryEntry?.threadId.flatMap { id in
            state.codeThread(id: id)
        }
        let hasBlockingOverlay = MorphOverlayKeyState.shared.isActive
            || MorphDropdownStack.shared.isOpen
            || (windowKind == .main && (state.isSettingsPresented || state.isCommandPalettePresented))
        guard let action = MorphArchiveShortcut.resolve(
            keyCode: event.keyCode,
            command: flags.contains(.command),
            shift: flags.contains(.shift),
            option: flags.contains(.option),
            control: flags.contains(.control),
            characters: event.characters,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            context: .init(
                windowKind: windowKind,
                hasBlockingOverlayOrSheet: hasBlockingOverlay,
                isCodeMode: true,
                isCodeThreadViewActive: state.isCodeThreadViewActive,
                hasSelectedCodeThread: state.selectedCodeThread != nil,
                isChatActive: false,
                hasSelectedChatRoom: false,
                isSecondaryCodeRenaming: secondaryEntry?.isRenaming == true,
                hasSecondaryCodeThread: secondaryThread != nil,
                isRepeat: event.isARepeat
            )
        ) else {
            return false
        }
        switch action {
        case .codeThread:
            guard let thread = windowKind == .secondaryCode ? secondaryThread : state.selectedCodeThread else {
                return false
            }
            Task { await state.archiveCodeThread(id: thread.id, archived: !thread.isEffectivelyArchived) }
            return true
        case .chatRoom:
            return false
        case .swallow:
            return true
        }
    }

    /// Scrolls the active Morph Code conversation to its top or bottom edge on `⌘↑` / `⌘↓`.
    /// Yields to editable text controls (including a non-empty composer), embedded terminals, and web views.
    static func handleCodeScroll(_ event: NSEvent, in window: NSWindow, state: MorphAppState) -> Bool {
        guard event.window == nil || event.window === window else { return false }
        let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
        guard flags == .command,
              event.keyCode == CodeScrollShortcut.upArrowKeyCode || event.keyCode == CodeScrollShortcut.downArrowKeyCode else {
            return false
        }
        let windowKind = Self.classifyWindow(window)
        let secondaryEntry = windowKind == .secondaryCode
            ? MorphSecondaryCodeWindowRegistry.shared.entry(for: window)
            : nil
        let secondaryThread = secondaryEntry?.threadId.flatMap { id in
            state.codeThread(id: id)
        }
        let hasBlockingOverlay = MorphOverlayKeyState.shared.isActive
            || MorphDropdownStack.shared.isOpen
            || (windowKind == .main && (
                state.isSettingsPresented
                || state.isCommandPalettePresented
                || state.canDismissCodeOverviewOverlay
            ))
        let isFullInspectorActive = windowKind == .main && state.isCodeInspectorFullView
        let activeInspectorKind = state.codeInspectorTabs.active?.kind
        let isConversationFullInspector = activeInspectorKind == .sideChat || activeInspectorKind == .subagent
        let isCoveredByNonConversationFullInspector = isFullInspectorActive && !isConversationFullInspector
        let preferSideChatOnly = isFullInspectorActive && isConversationFullInspector

        guard let action = CodeScrollShortcut.resolve(
            keyCode: event.keyCode,
            command: flags.contains(.command),
            shift: flags.contains(.shift),
            option: flags.contains(.option),
            control: flags.contains(.control),
            context: .init(
                windowKind: windowKind,
                hasBlockingOverlayOrSheet: hasBlockingOverlay,
                isCodeMode: true,
                isCodeThreadViewActive: state.isCodeThreadViewActive,
                hasSelectedCodeThread: state.selectedCodeThread != nil,
                isCoveredByNonConversationFullInspector: isCoveredByNonConversationFullInspector,
                isSecondaryCodeRenaming: secondaryEntry?.isRenaming == true,
                hasSecondaryCodeThread: secondaryThread != nil,
                focusTarget: Self.classifyScrollFocusTarget(window.firstResponder),
                isRepeat: event.isARepeat
            )
        ) else {
            return false
        }
        switch action {
        case .swallow:
            return true
        case .scrollToTop:
            return MorphMacConversationScrollRegistry.shared.scrollCodeConversation(
                to: .top,
                in: window,
                preferSideChatOnly: preferSideChatOnly
            )
        case .scrollToBottom:
            return MorphMacConversationScrollRegistry.shared.scrollCodeConversation(
                to: .bottom,
                in: window,
                preferSideChatOnly: preferSideChatOnly
            )
        }
    }

    private static func classifyScrollFocusTarget(_ responder: NSResponder?) -> CodeScrollShortcut.FocusTarget {
        guard let responder else { return .none }
        if MorphMarkdownNSTextView.isFindBarResponder(responder) {
            return .otherEditableText
        }
        if responder is MorphInteractiveTerminalNSView {
            return .terminal
        }
        if Self.isInsideWebView(responder) {
            return .webView
        }
        if let composer = responder as? MorphComposerNSTextView {
            guard composer.isEditable else { return .readOnlyText }
            if composer.allowsConversationEdgeScrollWhenEmpty,
               composer.string.isEmpty,
               !composer.hasMarkedText() {
                return .emptyMainComposer
            }
            return .activeMainComposer
        }
        if let textView = responder as? NSTextView {
            return textView.isEditable ? .otherEditableText : .readOnlyText
        }
        if responder is NSTextField || responder is NSText {
            return .otherEditableText
        }
        return .none
    }

    private static func isInsideWebView(_ responder: NSResponder) -> Bool {
        if responder is WKWebView {
            return true
        }
        var current = responder as? NSView
        while let view = current {
            if view is WKWebView {
                return true
            }
            current = view.superview
        }
        return false
    }

    /// A mouse side button always navigates. ⌘Z only navigates when there is nothing to undo.
    static func handleHistory(_ event: NSEvent, in window: NSWindow, state: MorphAppState) -> Bool {
        let mouse = event.type == .otherMouseDown
        let responder = window.firstResponder
        if mouse {
            guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  event.buttonNumber == 3 || event.buttonNumber == 4 else { return false }
        } else {
            if let text = responder as? NSTextView, text.hasMarkedText() || text.undoManager?.canUndo == true {
                return false
            }
            if state.canUndoLastAction {
                guard !event.isARepeat else { return true }
                Task { await state.undoLastAction() }
                return true
            }
            guard !event.isARepeat, responder?.undoManager?.canUndo != true,
                  !(responder is MorphInteractiveTerminalNSView) else { return false }
            if let text = responder as? NSTextView, text.isEditable, !(text is MorphComposerNSTextView) {
                return false
            }
        }
        guard isMainWindow(window) else { return false }
        let forward = mouse && event.buttonNumber == 4
        if state.isCodeInspectorPresented, let tab = state.codeInspectorTabs.active, tab.kind == .browser {
            let view = mouse ? window.contentView?.hitTest(event.locationInWindow) : responder as? NSView
            if let view, state.codeBrowserModel(forTabId: tab.id).hosts(view) { return false }
        }
        return state.navigateCodeThread(forward ? .forward : .back)
    }

    private static func classifyWindow(_ window: NSWindow) -> MorphArchiveShortcut.WindowKind {
        MorphArchiveShortcut.classifyWindow(
            identifier: window.identifier?.rawValue,
            title: window.title,
            isPanel: window is NSPanel,
            hasAttachedSheet: window.attachedSheet != nil,
            hasSheetParent: window.sheetParent != nil
        )
    }

    private static func isMainWindow(_ window: NSWindow) -> Bool {
        classifyWindow(window) == .main
    }

    /// When ⌘W last closed the panel's last tab, so a second ⌘W right after it never closes the window.
    private var lastPanelCloseAt: Date?

    /// Morph Code's tab keys, as Codex binds them: ⌘W closes the tab showing (the window once no tab shows), ⌥⌘W the
    /// other tabs, ⌃Tab / ⌃⇧Tab and ⇧⌘] / ⇧⌘[ move between tabs, and while a browser tab has the focus ⌘L, ⌘R,
    /// ⇧⌘R, ⌘←, ⌘→ and ⇧⌘C drive the browser. Returns nil when the key isn't one of them.
    private func routeCodeTabShortcut(_ event: NSEvent, flags: NSEvent.ModifierFlags, state: MorphAppState) -> Bool? {
        let command = flags.contains(.command)
        let shift = flags.contains(.shift)
        let option = flags.contains(.option)
        let control = flags.contains(.control)
        guard command || control else { return nil }

        let keyCode = event.keyCode
        let isInspectorCandidate =
            (keyCode == CodeInspectorShortcut.wKeyCode && command && !shift && !control)
            || (keyCode == CodeInspectorShortcut.tabKeyCode && control && !command && !option)
            || ((keyCode == CodeInspectorShortcut.leftBracketKeyCode || keyCode == CodeInspectorShortcut.rightBracketKeyCode) && command && shift && !control && !option)
        let isBrowserCandidate: Bool = {
            guard command && !option && !control else { return false }
            switch keyCode {
            case CodeBrowserShortcut.lKeyCode,
                 CodeBrowserShortcut.rKeyCode,
                 CodeBrowserShortcut.cKeyCode,
                 CodeBrowserShortcut.leftArrowKeyCode,
                 CodeBrowserShortcut.rightArrowKeyCode,
                 CodeInspectorShortcut.leftBracketKeyCode,
                 CodeInspectorShortcut.rightBracketKeyCode:
                return true
            default:
                if !shift, let key = event.charactersIgnoringModifiers, key == "[" || key == "]" {
                    return true
                }
                return false
            }
        }()
        guard isInspectorCandidate || isBrowserCandidate else { return nil }

        guard let window = NSApp.keyWindow else { return nil }
        if isBrowserCandidate,
           let detachedTabId = MorphDetachedPreviewWindowRegistry.shared.tabId(for: window) {
            let model = state.codeBrowserModel(forTabId: detachedTabId)
            if flags == .command, let key = event.charactersIgnoringModifiers, key == "[" || key == "]" {
                if key == "[" { model.goBack() } else { model.goForward() }
                return true
            }
            if let action = CodeBrowserShortcut.resolve(
                keyCode: keyCode,
                command: command,
                shift: shift,
                option: option,
                control: control,
                isEditingText: model.isEditingText || model.isAddressFocused
            ) {
                switch action {
                case .focusAddressBar: model.addressFocusRequest &+= 1
                case .reload: model.reload()
                case .reloadIgnoringCache: model.reloadIgnoringCache()
                case .back: model.goBack()
                case .forward: model.goForward()
                case .copyURL:
                    let url = model.currentURL
                    guard !url.isEmpty else { return true }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url, forType: .string)
                    state.showInfo(L("Copied link."))
                }
                return true
            }
            return nil
        }

        // The main window only: a thread's own window (`code-thread`) has no right panel, and other windows keep ⌘W.
        guard Self.isMainWindow(window) else { return nil }

        if isBrowserCandidate, state.isCodeInspectorPresented,
           let active = state.codeInspectorTabs.active, active.kind == .browser,
           let responder = window.firstResponder as? NSView,
           state.codeBrowserModel(forTabId: active.id).hosts(responder) {
            let tabId = active.id
            let model = state.codeBrowserModel(forTabId: tabId)
            // Keep browser history local when the page has keyboard focus.
            if flags == .command, let key = event.charactersIgnoringModifiers, key == "[" || key == "]" {
                if key == "[" { model.goBack() } else { model.goForward() }
                return true
            }
            if let action = CodeBrowserShortcut.resolve(
                keyCode: keyCode,
                command: command,
                shift: shift,
                option: option,
                control: control,
                isEditingText: model.isEditingText || model.isAddressFocused
            ) {
                switch action {
                case .focusAddressBar: model.addressFocusRequest &+= 1
                case .reload: model.reload()
                case .reloadIgnoringCache: model.reloadIgnoringCache()
                case .back: model.goBack()
                case .forward: model.goForward()
                case .copyURL:
                    let url = model.currentURL.isEmpty ? (state.codeInspectorTabs.tab(tabId)?.url ?? "") : model.currentURL
                    guard !url.isEmpty else { return true }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url, forType: .string)
                    state.showInfo(L("Copied link."))
                }
                return true
            }
        }

        guard isInspectorCandidate else { return nil }
        let justClosed = lastPanelCloseAt.map { Date().timeIntervalSince($0) < 0.8 } ?? false
        guard let action = CodeInspectorShortcut.resolve(
            keyCode: keyCode,
            command: command,
            shift: shift,
            option: option,
            control: control,
            context: .init(
                isCodeMainWindow: true,
                isPanelPresented: state.isCodeInspectorPresented,
                hasTabs: !state.codeInspectorTabs.isEmpty,
                isRepeat: event.isARepeat,
                didJustClosePanel: justClosed
            )
        ) else { return nil }
        switch action {
        case .closeTab:
            if state.closeActiveCodeInspectorTab() {
                lastPanelCloseAt = Date()
            }
        case .closeOtherTabs:
            state.closeOtherCodeInspectorTabs()
        case .nextTab:
            state.selectAdjacentCodeInspectorTab(1)
        case .previousTab:
            state.selectAdjacentCodeInspectorTab(-1)
        case .swallow:
            break
        }
        return true
    }
}

/// Keeps SwiftUI `.onHover` responsive across all `NSHostingView`s after AppKit text views obscure the cursor
/// during keyboard input (`NSCursor.setHiddenUntilMouseMoves(true)` / `SLSObscureCursor`).
@MainActor
private final class MorphMacCursorHoverRecoveryMonitor {
    static let shared = MorphMacCursorHoverRecoveryMonitor()

    private var eventMonitor: Any?
    private var notificationObservers: [NSObjectProtocol] = []
    private var policy = MacCursorHoverRecoveryPolicy()

    func installIfNeeded() {
        guard eventMonitor == nil else { return }

        let mask: NSEvent.EventTypeMask = [
            .keyDown,
            .mouseMoved,
            .mouseEntered,
            .mouseExited,
            .leftMouseDown,
            .rightMouseDown,
            .otherMouseDown,
            .scrollWheel,
        ]
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handle(event)
            return event
        }

        let center = NotificationCenter.default
        notificationObservers.append(
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleActivation()
                }
            }
        )
        notificationObservers.append(
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleActivation()
                }
            }
        )
        notificationObservers.append(
            center.addObserver(forName: .morphCursorRevealAfterSubmit, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handlePostSubmitReveal()
                }
            }
        )
    }

    private func handle(_ event: NSEvent) {
        guard NSApp.isActive else { return }
        let now = event.timestamp > 0 ? event.timestamp : ProcessInfo.processInfo.systemUptime

        if event.type == .keyDown {
            let screenPoint = NSEvent.mouseLocation
            let point = MacCursorHoverRecoveryPolicy.Point(x: Double(screenPoint.x), y: Double(screenPoint.y))
            policy.recordKeyDown(timestamp: now, mouseLocation: point)
            return
        }

        guard let kind = Self.pointerKind(for: event.type) else { return }

        // Avoid firing the 750ms SLSRevealCursor fallback on every scroll tick unless cursor is actually obscured.
        if kind == .scrollWheel && !policy.cursorPotentiallyObscured {
            return
        }

        // Only query WindowServer (`NSEvent.mouseLocation`) when needed for keyDown-to-mouseMoved travel checks.
        let point: MacCursorHoverRecoveryPolicy.Point
        if kind == .mouseMoved && policy.cursorPotentiallyObscured {
            let screenPoint = NSEvent.mouseLocation
            point = MacCursorHoverRecoveryPolicy.Point(x: Double(screenPoint.x), y: Double(screenPoint.y))
        } else {
            point = MacCursorHoverRecoveryPolicy.Point(x: 0, y: 0)
        }

        if policy.shouldRevealOnPointerEvent(kind: kind, timestamp: now, mouseLocation: point) {
            NSCursor.setHiddenUntilMouseMoves(false)
        }
    }

    private func handleActivation() {
        let now = ProcessInfo.processInfo.systemUptime
        policy.recordWindowActivation(timestamp: now)
        if NSApp.isActive {
            NSCursor.setHiddenUntilMouseMoves(false)
        }
    }

    private func handlePostSubmitReveal() {
        let now = ProcessInfo.processInfo.systemUptime
        policy.recordPromptSubmitReveal(timestamp: now)
        if NSApp.isActive {
            NSCursor.setHiddenUntilMouseMoves(false)
        }
    }

    private static func pointerKind(for type: NSEvent.EventType) -> MacCursorHoverRecoveryPolicy.PointerEventKind? {
        switch type {
        case .mouseMoved:
            return .mouseMoved
        case .mouseEntered:
            return .mouseEntered
        case .mouseExited:
            return .mouseExited
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            return .mouseDown
        case .scrollWheel:
            return .scrollWheel
        default:
            return nil
        }
    }
}

/// The main Morph Code window.
private struct MorphMainWindow: View {
    @Bindable var state: MorphAppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        MorphRootView(state: state)
            .morphObservesWindowVisibility()
            .background { MorphMainWindowPlacementBridge() }
            .onAppear {
                MorphControlShortcutMonitor.shared.installIfNeeded(state: state)
                MorphMacCursorHoverRecoveryMonitor.shared.installIfNeeded()
                MorphMacFocusDismissalMonitor.shared.installIfNeeded()
                MorphNotificationManager.shared.setMainWindowOpener {
                    openWindow(id: "main")
                }
            }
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

/// Tracks open detached Code thread windows so key-down monitors can resolve their live thread without
/// relying on SwiftUI `@FocusedValue` updates across AppKit text views.
@MainActor
private final class MorphSecondaryCodeWindowRegistry {
    static let shared = MorphSecondaryCodeWindowRegistry()

    struct Entry {
        weak var window: NSWindow?
        var threadId: String?
        var isRenaming: Bool
    }

    private var entries: [ObjectIdentifier: Entry] = [:]

    func update(window: NSWindow, threadId: String?, isRenaming: Bool) {
        entries[ObjectIdentifier(window)] = Entry(window: window, threadId: threadId, isRenaming: isRenaming)
        prune()
    }

    func remove(window: NSWindow?) {
        guard let window else { return }
        entries.removeValue(forKey: ObjectIdentifier(window))
        prune()
    }

    func entry(for window: NSWindow) -> Entry? {
        prune()
        guard let entry = entries[ObjectIdentifier(window)], entry.window === window else { return nil }
        return entry
    }

    private func prune() {
        entries = entries.filter { $0.value.window != nil }
    }
}

private struct MorphSecondaryCodeWindowBridge: NSViewRepresentable {
    let threadId: String?
    let isRenaming: Bool

    final class BridgeNSView: NSView {
        var threadId: String?
        var isRenaming = false
        private weak var registeredWindow: NSWindow?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil {
                detach()
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            sync()
        }

        func detach() {
            MorphSecondaryCodeWindowRegistry.shared.remove(window: registeredWindow ?? window)
            registeredWindow = nil
        }

        func sync() {
            if let prev = registeredWindow, prev !== window {
                MorphSecondaryCodeWindowRegistry.shared.remove(window: prev)
                registeredWindow = nil
            }
            guard let window else { return }
            registeredWindow = window
            MorphSecondaryCodeWindowRegistry.shared.update(window: window, threadId: threadId, isRenaming: isRenaming)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> BridgeNSView {
        let view = BridgeNSView()
        view.threadId = threadId
        view.isRenaming = isRenaming
        return view
    }

    func updateNSView(_ nsView: BridgeNSView, context: Context) {
        nsView.threadId = threadId
        nsView.isRenaming = isRenaming
        nsView.sync()
    }

    static func dismantleNSView(_ nsView: BridgeNSView, coordinator: ()) {
        nsView.detach()
    }
}

/// A Morph Code thread in its own window, beside the main one. It shows the thread in the workspace the main window
/// uses, bound to the thread: the window keeps its own composer, model, effort and permission mode, and sending,
/// approving or answering here leaves the main window's selection alone. Opened without a thread, it lists active
/// threads to pick one.
struct MorphSecondaryCodeWindow: View {
    @Bindable var state: MorphAppState
    @Binding var threadId: String?
    @Environment(\.openWindow) private var openWindow
    @State private var threadPendingRename: CodeThread?

    private var thread: CodeThread? {
        guard let threadId else { return nil }
        return state.codeThreadBox(for: threadId).thread
    }

    var body: some View {
        ZStack(alignment: .top) {
            Group {
                if let thread {
                    MorphCodeWorkspaceView(state: state, topInset: MorphRootView.headerHeight, boundThreadId: thread.id)
                } else {
                    picker
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            MorphMacHeaderFadeOverlay(headerHeight: MorphRootView.headerHeight)
            header
        }
        // The bar takes the title bar's place, beside the traffic lights, as in the main window.
        .ignoresSafeArea()
        .frame(minWidth: 560, minHeight: 480)
        .background(AnymorphColor.bgBase)
        .morphDialog(item: $threadPendingRename) { target in
            MorphDialogContent.renameCodeThread(target, state: state)
        }
        .morphDialogHost()
        .morphNotices(state, extraTopPadding: state.codeTopBannerNoticeOffset(for: thread, includeFindBar: false))
        .environment(\.locale, state.effectiveLocale)
        .morphObservesWindowVisibility()
        .navigationTitle(thread?.title ?? "Morph Code")
        .background {
            MorphSecondaryCodeWindowBridge(threadId: threadId, isRenaming: threadPendingRename != nil)
        }
        .onAppear {
            MorphControlShortcutMonitor.shared.installIfNeeded(state: state)
        }
        .focusedSceneValue(\.morphCodeThreadContext, focusedCodeThreadContext)
    }

    private var focusedCodeThreadContext: MorphFocusedCodeThreadContext {
        let current = thread
        let renameAction: (@MainActor () -> Void)? = current.map { target in
            { @MainActor in threadPendingRename = target }
        }
        return MorphFocusedCodeThreadContext(
            thread: current,
            isCodeModeActive: true,
            isSecondaryWindow: true,
            rename: renameAction
        )
    }

    /// The window's bar, drawn as the main window's: room for the traffic lights, the thread's title dropdown button
    /// (holding thread actions and Switch Thread), and Open in Main Window.
    private var header: some View {
        HStack(spacing: 6) {
            Color.clear.frame(width: MorphRootView.trafficLightsWidth, height: 1)
            if let thread {
                MorphCodeThreadActionsMenu(
                    state: state,
                    thread: thread,
                    contextHelp: state.codeHeaderContext(for: thread),
                    includesMainWindowActions: false,
                    onRename: { threadPendingRename = thread },
                    switcherThreads: Array(activeSwitcherThreads.prefix(40)),
                    onSwitchThread: { threadId = $0 }
                )
                Spacer(minLength: 8)
                MorphCodeInlineSyncIndicator(state: state, threadId: thread.id)
                Button(L("Open in Main Window")) {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                    Task { await state.selectCodeThread(thread) }
                }
                .morphPill(.secondary)
            } else {
                Text(L("Thread for This Window"))
                    .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
                    .padding(.horizontal, 10)
                    .morphWindowTitlebar()
                Spacer(minLength: 8)
            }
        }
        .padding(.trailing, 10)
        .frame(height: MorphRootView.headerHeight)
        .background {
            Color.clear
                .morphWindowTitlebar()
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

    private var picker: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(activeSwitcherThreads) { item in
                    let status = state.codeVisualStatus(of: item)
                    let projectName = state.codeCatalogIndex.projectName(for: item)
                    MorphSidebarRow(
                        item.title,
                        subtitle: projectName,
                        isSelected: false,
                        action: { threadId = item.id },
                        leading: { EmptyView() },
                        trailing: {
                            if status == .running {
                                MorphAntigravityDots(dotSize: 2.5, spacing: 2.2)
                                    .frame(width: 14, height: 14)
                            } else if status.needsAttention {
                                MorphCodeStatusDot(status, size: 7)
                            }
                        },
                        subtitleLeading: {
                            if projectName != nil {
                                CodeProjectIconView(appearance: state.codeProjectAppearance(forProjectId: item.projectId), size: 12)
                            }
                        }
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
            .padding(.top, 12 + MorphRootView.headerHeight)
        }
        .contentMargins(.top, MorphRootView.headerHeight, for: .scrollIndicators)
    }
}

private struct MorphMenuBarCodeHighlight: Identifiable {
    let thread: CodeThread
    let status: CodeThreadVisualStatus
    let subtitle: String

    var id: String { thread.id }
}

private extension MorphAppState {
    var menuBarSummary: MorphMenuBarSummary {
        // Read promoted scalars (`codeMenuBarMascotState`, `codeLiveRunCount`, `codePendingApprovalCount`,
        // `codeHighestAttentionStatus`) so menu-bar chrome never observes `codeLiveRuns` or `codeCatalogIndex`.
        let highestAttention = codeHighestAttentionStatus
        let effectiveCodeApprovals = max(
            codePendingApprovalCount,
            highestAttention == .awaitingAction ? 1 : 0
        )
        let codeRuns = codeLiveRunCount
        let codeMascot = codeMenuBarMascotState
        let resolved = MorphMenuBarSummary.resolve(
            isOffline: !localBridgeOnline,
            codePendingApprovalCount: effectiveCodeApprovals,
            codeLiveStates: codeRuns > 0 ? [codeMascot] : [],
            hasUnreadFailedCode: highestAttention == .failed,
            hasUnreadCompletedCode: highestAttention == .completedUnread
        )
        return MorphMenuBarSummary(
            mascotState: resolved.mascotState,
            runningCount: codeRuns,
            pendingApprovalCount: max(0, effectiveCodeApprovals)
        )
    }

    /// Up to 3 active or attention-needing Morph Code threads for the menu-bar popover, sorted by urgency.
    func menuBarHighlightedCodeThreads(limit: Int = 3) -> [MorphMenuBarCodeHighlight] {
        var candidates: [MorphMenuBarCodeHighlight] = []
        candidates.reserveCapacity(8)

        for thread in listedCodeThreads {
            let status = codeVisualStatus(of: thread)
            guard status != .idle else { continue }
            let run = codeLiveRuns[thread.id]
            let subtitle: String
            switch status {
            case .awaitingAction:
                subtitle = "Code · \(L("Needs Approval"))"
            case .failed:
                subtitle = L("Failed · Unread")
            case .running:
                let mascotState = run?.mascotState ?? .working
                subtitle = "Code · \(mascotState.subtitle)"
            case .completedUnread:
                subtitle = L("Done · Unread")
            case .idle:
                continue
            }
            candidates.append(MorphMenuBarCodeHighlight(
                thread: thread,
                status: status,
                subtitle: subtitle
            ))
        }

        candidates.sort { lhs, rhs in
            if lhs.status != rhs.status {
                return lhs.status < rhs.status
            }
            return lhs.thread.id < rhs.thread.id
        }
        return Array(candidates.prefix(max(0, limit)))
    }
}

/// Lazy shell for the menu bar popover so `MorphMenuBarPopoverContent` (and its mascot views / thread scans)
/// are only mounted while the popover is actually open — zero background memory or observation churn when closed.
private struct MorphMenuBarView: View {
    let state: MorphAppState
    @State private var isPopoverVisible = false

    var body: some View {
        Group {
            if isPopoverVisible {
                MorphMenuBarPopoverContent(state: state)
            } else {
                Color.clear
                    .frame(width: 300, height: 180)
            }
        }
        .onAppear { isPopoverVisible = true }
        .onDisappear { isPopoverVisible = false }
    }
}

/// Menu bar popover: live Morph Code mascot, active or attention-needing threads, and quick actions.
private struct MorphMenuBarPopoverContent: View {
    @Bindable var state: MorphAppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let summary = state.menuBarSummary
        let highlightedCode = state.menuBarHighlightedCodeThreads(limit: 3)

        VStack(alignment: .leading, spacing: 12) {
            menuBarHeader(summary: summary)

            if !highlightedCode.isEmpty {
                VStack(spacing: 0) {
                    ForEach(highlightedCode) { item in
                        let threadTitle = item.thread.title.trimmingCharacters(in: .whitespacesAndNewlines)
                        Button {
                            showMainWindow()
                            Task { await state.selectCodeThread(item.thread) }
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(threadTitle.isEmpty ? L("New Thread") : threadTitle)
                                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                                        .lineLimit(1)
                                    Text(item.subtitle)
                                        .anymorphText(.caption, weight: .base, color: codeHighlightColor(for: item.status), tabular: true)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(AnymorphColor.fgQuaternary)
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.morphPlain)

                        if item.id != highlightedCode.last?.id {
                            AnymorphDivider()
                                .padding(.horizontal, 12)
                        }
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                        .fill(AnymorphColor.bgSubtle)
                )
                .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
            } else {
                // Morph Code summary card when no live/attention thread rows are expanded above.
                let runningCodeCount = state.codeLiveRunCount
                let pendingCodeApprovals = state.pendingCodeApprovalCount
                Button {
                    showMainWindow()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "terminal")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(AnymorphColor.fgSecondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Morph Code")
                                .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                            Text(
                                runningCodeCount > 0
                                    ? L("%1$@ running · %2$@ pending approval", runningCodeCount, pendingCodeApprovals)
                                    : pendingCodeApprovals > 0
                                        ? L("%@ pending approval", pendingCodeApprovals)
                                        : L("%@ threads", state.listedCodeThreads.count)
                            )
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                        }
                        Spacer()
                        if pendingCodeApprovals > 0 {
                            MorphCountBadge(pendingCodeApprovals)
                        }
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(AnymorphColor.fgQuaternary)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 40)
                    .background(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous).fill(AnymorphColor.bgSubtle))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
            }

            AnymorphDivider()

            HStack(spacing: 4) {
                Button(L("Sync")) {
                    Task { await state.syncNow(userInitiated: true) }
                }
                .morphPill(.plain)
                Button(L("Settings")) {
                    showMainWindow()
                    state.openSettings()
                }
                .morphPill(.plain)
                Spacer()
                Button("Open Morph Code", action: showMainWindow)
                    .morphPill(.primary)
            }

            Button {
                NSApp.terminate(nil)
            } label: {
                HStack {
                    Text("Quit Morph Code")
                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgSecondary)
                    Spacer()
                    Text("⌘Q")
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, monospaced: true)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
        }
        .padding(14)
        .frame(width: 300)
        .background(AnymorphColor.bgBase)
    }

    private func menuBarHeader(summary: MorphMenuBarSummary) -> some View {
        let statusLine = headerStatusLine(for: summary)
        let daemonLine = state.localBridgeOnline ? L("Local daemon connected") : L("Local daemon offline")

        return HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                    .fill(AnymorphColor.bgSubtle)
                MorphMascotView(
                    state: summary.mascotState,
                    size: 40,
                    usageLevel: .low,
                    tightCrop: true,
                    tracksPointer: true
                )
            }
            .frame(width: 48, height: 48)

            VStack(alignment: .leading, spacing: 4) {
                Text("Morph Code")
                    .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
                Text(statusLine)
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary, tabular: true)
                    .lineLimit(1)
                if statusLine != daemonLine {
                    Text(daemonLine)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Morph Code, \(statusLine)")
    }

    private func headerStatusLine(for summary: MorphMenuBarSummary) -> String {
        if !state.localBridgeOnline {
            return L("Local daemon offline")
        }
        if summary.pendingApprovalCount > 0 && summary.runningCount > 0 {
            return L("%1$@ running · %2$@ pending approval", summary.runningCount, summary.pendingApprovalCount)
        }
        if summary.pendingApprovalCount > 0 {
            return L("%@ pending approval", summary.pendingApprovalCount)
        }
        if summary.runningCount > 0 {
            return L("%@ running__v3", summary.runningCount)
        }
        return L("Local daemon connected")
    }

    private func codeHighlightColor(for status: CodeThreadVisualStatus) -> Color {
        switch status {
        case .awaitingAction: return AnymorphColor.caution
        case .failed: return AnymorphColor.statusError
        case .completedUnread: return AnymorphColor.statusDone
        case .running, .idle: return AnymorphColor.fgTertiary
        }
    }

    private func showMainWindow() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}
