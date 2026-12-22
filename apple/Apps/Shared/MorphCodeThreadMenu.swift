import SwiftUI
import UniformTypeIdentifiers
import MorphCore
#if os(macOS)
import AppKit
#endif

// MARK: - Thread actions menu
//
// A Morph Code thread's actions as system menu items, shared by the header title dropdown on a Mac and in a thread's
// own window, a right-click on a sidebar row, and the iPhone and iPad thread menus, so each place lists the same
// actions in the same order. They are plain commands, so the system draws them: the menu sizes to its titles, the
// shortcuts the menu bar's Chat menu runs show on the trailing edge, submenus open as a menu's do, and VoiceOver and
// type-to-select work as in any menu. Menus that choose a value with rich rows, such as the composer's model, stay
// `MorphDropdown`.

/// The thread's actions, to put inside a `Menu` or `.contextMenu`.
struct MorphCodeThreadMenuItems: View {
    @Bindable var state: MorphAppState
    let thread: CodeThread
    /// Renaming, scheduling, snoozing, grouping, handing off and deleting ask over the main window, so a thread's own
    /// window leaves them out; it renames in its own window through `onRename`.
    var includesMainWindowActions = true
    /// Renames in place of the main window's dialog.
    var onRename: (@MainActor () -> Void)? = nil
    /// Offers Stop Run while the thread works. Callers that already watch the live run pass it, so the menu does not
    /// observe every streamed update.
    var isRunning = false
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @Environment(\.morphOpenCodeThreadWindow) private var openCodeThreadWindow
    #endif

    var body: some View {
        if isRunning {
            Button {
                Task { await state.cancelCodeTurn(threadId: thread.id) }
            } label: {
                Label(L("Stop Run"), systemImage: "stop.circle")
            }
            Divider()
        }
        Button {
            Task { await state.toggleCodeThreadPinned(id: thread.id) }
        } label: {
            Label(thread.isPinned ? L("Unpin") : L("Pin"), systemImage: thread.isPinned ? "pin.slash" : "pin")
        }
        .morphMenuShortcut("p", modifiers: [.command, .option])
        #if os(macOS)
        if includesMainWindowActions {
            Button {
                if let openCodeThreadWindow {
                    openCodeThreadWindow(thread.id)
                } else {
                    openWindow(id: "code-thread", value: thread.id)
                }
            } label: {
                Label(L("Open in New Window"), systemImage: "macwindow.badge.plus")
            }
            .morphMenuShortcut("n", modifiers: [.command, .shift])
        }
        #endif

        Divider()
        if includesMainWindowActions || onRename != nil {
            Button {
                if let onRename {
                    onRename()
                } else {
                    state.codeThreadPendingRename = thread
                }
            } label: {
                Label(L("Rename…"), systemImage: "pencil")
            }
            .morphMenuShortcut("r", modifiers: [.command, .option])
        }
        if includesMainWindowActions {
            Button {
                Task { await state.regenerateCodeThreadTitle(id: thread.id) }
            } label: {
                Label(L("Regenerate Title"), systemImage: "sparkles")
            }
            CodeSnoozeNativeMenu(state: state, thread: thread)
            MorphCodeThreadGroupMenu(state: state, thread: thread)
        }
        memoryMenu
        Button {
            Task { await state.setCodeThreadUnread(id: thread.id, unread: thread.unreadCount == 0) }
        } label: {
            Label(
                thread.unreadCount > 0 ? L("Mark as Read") : L("Mark as Unread"),
                systemImage: thread.unreadCount > 0 ? "envelope.open" : "envelope.badge"
            )
        }

        Divider()
        if includesMainWindowActions {
            Button {
                state.codeThreadPendingDelegate = thread
            } label: {
                Label(L("Start Delegated Task…"), systemImage: "arrow.triangle.branch")
            }
            Button {
                state.editCodeSchedule(threadId: thread.id)
            } label: {
                Label(L("Schedule in This Thread…"), systemImage: "clock")
            }
        }
        Button {
            Task { await state.forkCodeThread(threadId: thread.id) }
        } label: {
            Label(L("Fork Thread"), systemImage: "arrow.branch")
        }
        if state.codeGitStatusByProject[thread.projectId]?.isRepo != false {
            Button {
                Task { await state.forkCodeThreadWithOptions(threadId: thread.id, createWorktree: true) }
            } label: {
                Label(L("Fork into New Worktree"), systemImage: "arrow.triangle.pull")
            }
        }

        Divider()
        #if os(iOS)
        Button {
            state.presentCodeThreadFind()
        } label: {
            Label(L("Find in Thread"), systemImage: "text.magnifyingglass")
        }
        #endif
        Button {
            state.copyCodeThreadDeepLink(id: thread.id)
        } label: {
            Label(L("Copy Thread Link"), systemImage: "link")
        }
        .morphMenuShortcut("l", modifiers: [.command, .option])
        if includesMainWindowActions {
            Button {
                state.codeHandoffSheetThreadId = thread.id
            } label: {
                Label(L("Hand off thread…"), systemImage: "arrow.up.forward.app")
            }
        }
        Button {
            exportMarkdown()
        } label: {
            Label(L("Export Markdown"), systemImage: "square.and.arrow.down")
        }
        if Self.continuesInCLI(thread) {
            Button {
                continueInCLI()
            } label: {
                Label(L("Continue in Terminal CLI"), systemImage: "terminal")
            }
        }

        Divider()
        Button {
            Task { await state.archiveCodeThread(id: thread.id, archived: !thread.isEffectivelyArchived) }
        } label: {
            Label(
                thread.isEffectivelyArchived ? L("Unarchive") : L("Archive__v2"),
                systemImage: thread.isEffectivelyArchived ? "tray.and.arrow.up" : "archivebox"
            )
        }
        .morphMenuShortcut("e", modifiers: .command)
        if includesMainWindowActions {
            Divider()
            Button(role: .destructive) {
                state.codeThreadPendingDelete = thread
            } label: {
                Label(L("Remove"), systemImage: "trash")
            }
        }
    }

    /// The thread's memory mode: each mode with what it does under it and a check on the current one. A Mac shows the
    /// current mode on the row's trailing edge, iPhone and iPad under its title.
    private var memoryMenu: some View {
        let current = thread.memoryMode ?? .inherit
        return Menu {
            ForEach(CodeMemoryMode.allCases.filter { $0 != .teamOnly }, id: \.self) { mode in
                Toggle(isOn: Binding(
                    get: { current == mode },
                    set: { isOn in
                        guard isOn, mode != current else { return }
                        Task { await state.setCodeThreadMemoryMode(threadId: thread.id, mode: mode) }
                    }
                )) {
                    Text(mode.label)
                    Text(mode.detail)
                }
            }
            Divider()
            Button {
                state.openSettings(.memory)
            } label: {
                Label(L("Open Memory Settings"), systemImage: "slider.horizontal.3")
            }
        } label: {
            Label(L("Memory"), systemImage: "brain.head.profile")
            #if os(iOS)
            Text(current.label)
            #endif
        }
        #if os(macOS)
        .badge(Text(current.label))
        #endif
    }

    /// Claude Code and Codex sessions can go on in their own CLI.
    static func continuesInCLI(_ thread: CodeThread) -> Bool {
        let provider = thread.provider.lowercased()
        return provider == "claude" || provider == "codex"
    }

    private func continueInCLI() {
        let threadId = thread.id
        Task {
            guard let handoff = await state.fetchCodeCLIHandoff(threadId: threadId) else { return }
            let command = handoff.command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard handoff.available, !command.isEmpty else {
                let reason = handoff.reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                state.showInfo(reason.isEmpty ? L("This thread can't be continued in Terminal CLI.") : reason)
                return
            }
            MorphClipboard.copy(command)
            state.showInfo(L("Copied Terminal CLI resume command."))
        }
    }

    /// Saves the conversation as a Markdown file on a Mac; iPhone and iPad copy it to the clipboard.
    private func exportMarkdown() {
        let threadId = thread.id
        Task {
            guard let export = await state.exportCodeThreadMarkdown(threadId: threadId) else { return }
            #if os(macOS)
            let panel = NSSavePanel()
            panel.nameFieldStringValue = export.filename
            panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
            panel.canCreateDirectories = true
            panel.prompt = L("Save")
            let save: (NSApplication.ModalResponse) -> Void = { response in
                guard response == .OK, let url = panel.url else { return }
                do {
                    try export.markdown.write(to: url, atomically: true, encoding: .utf8)
                    state.showInfo(L("Exported to %@.", url.lastPathComponent))
                } catch {
                    state.showError(L("Couldn't save Markdown file. %@", error.localizedDescription))
                }
            }
            if let window = NSApp.keyWindow ?? NSApp.mainWindow {
                panel.beginSheetModal(for: window, completionHandler: save)
            } else {
                save(panel.runModal())
            }
            #else
            MorphClipboard.copy(export.markdown)
            state.showInfo(L("Copied thread as Markdown."))
            #endif
        }
    }
}

/// The open thread's title in the header as a single capsule dropdown button (`Title v`), matching Codex's thread
/// header without a separate `…` icon. Both the main window and a thread's own window head the thread with it,
/// opening the system menu of `MorphCodeThreadMenuItems` (and an optional `Switch Thread` submenu in a secondary
/// thread window).
struct MorphCodeThreadActionsMenu: View {
    static let menuName = "code-thread-actions"

    @Bindable var state: MorphAppState
    let thread: CodeThread
    /// Displayed title (defaults to `thread.title`).
    var title: String? = nil
    /// Secondary tooltip text such as project/branch/target context.
    var contextHelp: String = ""
    /// Renaming, scheduling and deleting ask over the main window, so a thread's own window leaves them out
    /// unless a window-local `onRename` handler is provided.
    var includesMainWindowActions = true
    var onRename: (@MainActor () -> Void)? = nil
    /// Threads offered in a `Switch Thread` submenu at the top of the menu (used by a secondary thread window).
    var switcherThreads: [CodeThread] = []
    var onSwitchThread: ((String) -> Void)? = nil

    @State private var hovered = false
    @State private var isMenuOpen = false

    private var displayedTitle: String {
        title ?? thread.title
    }

    private var isHighlighted: Bool {
        hovered || isMenuOpen
    }

    private var tooltip: String {
        contextHelp.isEmpty ? L("Thread Actions") : contextHelp
    }

    var body: some View {
        Menu {
            if let onSwitchThread, !switcherThreads.isEmpty {
                Menu {
                    ForEach(switcherThreads) { item in
                        Toggle(isOn: Binding(
                            get: { item.id == thread.id },
                            set: { isOn in
                                if isOn { onSwitchThread(item.id) }
                            }
                        )) {
                            Label(
                                morphMenuLine(item.title, limit: 60),
                                systemImage: state.codeLiveRuns[item.id] != nil ? "circle.dotted" : "text.bubble"
                            )
                            if let project = state.codeProjects.first(where: { $0.id == item.projectId })?.name {
                                Text(project)
                            }
                        }
                    }
                } label: {
                    Label(L("Switch Thread"), systemImage: "arrow.left.arrow.right")
                }
                Divider()
            }
            MorphCodeThreadMenuItems(
                state: state,
                thread: thread,
                includesMainWindowActions: includesMainWindowActions,
                onRename: onRename
            )
        } label: {
            HStack(spacing: 5) {
                MorphThreadHeaderTitle(title: displayedTitle, threadId: thread.id)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(isHighlighted ? AnymorphColor.fgSecondary : AnymorphColor.fgTertiary)
                    .fixedSize()
            }
            .padding(.leading, 10)
            .padding(.trailing, 8)
            .frame(height: 28)
            .background(
                Capsule()
                    .fill(isHighlighted ? AnymorphColor.bgSurface : Color.clear)
            )
            .contentShape(Capsule())
            .animation(AnymorphMotion.fast, value: isHighlighted)
            .morphPointerCursor()
        }
        .morphNativeMenuButton(name: Self.menuName)
        .onHover { hovered = $0 }
        #if os(macOS)
        // A system menu doesn't say whose it is, so the one that opens while the pointer is on this button is
        // this button's. When tracking ends, re-check the pointer against the button bounds because AppKit can
        // swallow mouseExited during modal NSMenu tracking.
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
            if hovered { isMenuOpen = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            guard isMenuOpen else { return }
            isMenuOpen = false
            if let anchor = MorphNativeMenus.shared.button(Self.menuName, in: NSApp.keyWindow),
               let window = anchor.window {
                let pointInWindow = window.mouseLocationOutsideOfEventStream
                let pointInAnchor = anchor.convert(pointInWindow, from: nil)
                hovered = anchor.bounds.contains(pointInAnchor)
            } else {
                hovered = false
            }
        }
        #endif
        .help(tooltip)
        .accessibilityLabel(displayedTitle)
        .accessibilityHint(L("Thread Actions"))
    }
}
