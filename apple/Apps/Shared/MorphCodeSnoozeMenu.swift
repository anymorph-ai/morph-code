import SwiftUI
import MorphCore
#if os(macOS)
import AppKit
#endif

// Snoozing a Morph Code thread, the way T3 Code's thread sidebar does it: one click on a wake time from the row, the
// header's … menu, a right-click, ⌃⌘S or ⌘K, with the snoozed threads listed in the sidebar and Undo on the notice.
// A wake time with an instruction to run still goes through `CodeSmartSnoozeSheet`, from the menu's last row.

private enum CodeSnoozeMenuEntry {
    case separator
    case action(title: String, subtitle: String?, symbol: String, perform: @MainActor () -> Void)

    @MainActor
    static func entries(state: MorphAppState, thread: CodeThread) -> [CodeSnoozeMenuEntry] {
        var items: [CodeSnoozeMenuEntry] = []
        if state.isCodeThreadSnoozed(thread) {
            items.append(.action(title: L("Wake Now"), subtitle: nil, symbol: "sun.max") {
                Task { await state.wakeCodeThread(id: thread.id) }
            })
            items.append(.separator)
        }
        for preset in CodeSnooze.presets() {
            items.append(.action(
                title: preset.label,
                subtitle: preset.isIndefinite ? nil : preset.detail,
                symbol: preset.symbol
            ) {
                Task { await state.snoozeCodeThread(id: thread.id, preset: preset) }
            })
        }
        if let schedule = state.nextActiveCodeSchedule(for: thread.id) {
            items.append(.action(
                title: L("Next Scheduled Run"),
                subtitle: MorphCodeScheduledView.runTime(schedule.nextRunAt),
                symbol: "clock.badge.checkmark"
            ) {
                Task { await state.snoozeCodeThreadUntilSchedule(id: thread.id, schedule: schedule) }
            })
        }
        items.append(.separator)
        items.append(.action(title: L("Custom Time or Instruction…"), subtitle: nil, symbol: "calendar.badge.clock") {
            state.codeSmartSnoozeThread = thread
        })
        return items
    }
}

/// The snooze choices as system menu items: wake now for a snoozed thread, the wake times with each time under its
/// label, the thread's next scheduled run, and the sheet for an exact time or an instruction.
struct CodeSnoozeMenuItems: View {
    @Bindable var state: MorphAppState
    let thread: CodeThread

    var body: some View {
        let entries = CodeSnoozeMenuEntry.entries(state: state, thread: thread)
        ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
            switch entry {
            case .separator:
                Divider()
            case .action(let title, let subtitle, let symbol, let perform):
                Button(action: perform) {
                    Label(title, systemImage: symbol)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                    }
                }
            }
        }
    }
}

/// The same choices as a submenu of the thread menus on every platform.
struct CodeSnoozeNativeMenu: View {
    @Bindable var state: MorphAppState
    let thread: CodeThread

    var body: some View {
        Menu {
            CodeSnoozeMenuItems(state: state, thread: thread)
        } label: {
            Label(L("Snooze__code"), systemImage: "moon.zzz")
        }
    }
}

#if os(macOS)
/// Pops up the wake-time system menu under the header's … button for ⌃⌘S and ⌘K, keeping item targets alive across
/// tracking without adding a standalone snooze button to the header.
@MainActor
private final class CodeSnoozePopUpPresenter: NSObject {
    private static var active: CodeSnoozePopUpPresenter?
    private var actions: [Int: @MainActor () -> Void] = [:]

    private func buildMenu(state: MorphAppState, thread: CodeThread) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in CodeSnoozeMenuEntry.entries(state: state, thread: thread) {
            switch entry {
            case .separator:
                menu.addItem(.separator())
            case .action(let title, let subtitle, let symbol, let perform):
                let tag = actions.count
                actions[tag] = perform
                let item = NSMenuItem(title: title, action: #selector(invoke(_:)), keyEquivalent: "")
                item.target = self
                item.tag = tag
                item.isEnabled = true
                if let subtitle, !subtitle.isEmpty {
                    item.subtitle = subtitle
                }
                item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                menu.addItem(item)
            }
        }
        return menu
    }

    @objc private func invoke(_ sender: NSMenuItem) {
        actions[sender.tag]?()
    }

    static func popUp(state: MorphAppState, thread: CodeThread, under anchor: NSView) {
        let presenter = CodeSnoozePopUpPresenter()
        let menu = presenter.buildMenu(state: state, thread: thread)
        active = presenter
        let point = NSPoint(x: 0, y: anchor.isFlipped ? anchor.bounds.maxY + 4 : -4)
        // On the next turn, so the menu doesn't start tracking inside a SwiftUI update.
        DispatchQueue.main.async {
            withExtendedLifetime(presenter) {
                _ = menu.popUp(positioning: nil, at: point, in: anchor)
            }
            DispatchQueue.main.async {
                if active === presenter {
                    active = nil
                }
            }
        }
    }
}
#endif

extension MorphAppState {
    /// Opens the wake times under the open thread's header title menu button, for ⌃⌘S and ⌘K; ↑ ↓ and Return pick
    /// one. Without the button on screen, the sheet for a time or an instruction opens instead.
    func openCodeThreadSnoozeMenu(for thread: CodeThread? = nil) {
        guard let targetThread = thread ?? selectedCodeThread else { return }
        #if os(macOS)
        let menus = MorphNativeMenus.shared
        if let anchor = menus.button(MorphCodeThreadActionsMenu.menuName, in: NSApp.keyWindow)
            ?? menus.button(MorphCodeThreadActionsMenu.menuName, in: nil) {
            CodeSnoozePopUpPresenter.popUp(state: self, thread: targetThread, under: anchor)
            return
        }
        #endif
        codeSmartSnoozeThread = targetThread
    }
}

#if os(macOS)
/// The snooze button a thread row shows on hover, in the 12pt-tall slot the status mark leaves, so the row keeps
/// its height. `isMenuOpen` tells the row to keep its hover buttons while its menu is open, since the pointer leaves
/// the row for the menu.
struct CodeThreadQuickSnoozeButton: View {
    @Bindable var state: MorphAppState
    let thread: CodeThread
    @Binding var isMenuOpen: Bool
    @State private var hovered = false

    static func menuName(_ threadId: String) -> String { "code-row-snooze:\(threadId)" }

    var body: some View {
        Color.clear
            .frame(width: 14, height: 12)
            .overlay {
                Menu {
                    CodeSnoozeMenuItems(state: state, thread: thread)
                } label: {
                    Image(systemName: "moon.zzz")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(hovered || isMenuOpen ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                        .frame(width: 20, height: 20)
                        .background(
                            RoundedRectangle(cornerRadius: AnymorphRadius.xs, style: .continuous)
                                .fill(hovered || isMenuOpen ? AnymorphColor.sidebarSelected : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .morphNativeMenuButton(name: Self.menuName(thread.id))
                .fixedSize()
                .onHover { hovered = $0 }
                // A system menu doesn't say whose it is, so the one that opens while the pointer is on this button is
                // this button's.
                .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
                    if hovered { isMenuOpen = true }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
                    if isMenuOpen { isMenuOpen = false }
                }
                .help(L("Snooze__code"))
                .accessibilityLabel(L("Snooze__code"))
                .accessibilityIdentifier("code-row-snooze")
            }
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
    }
}
#endif

// MARK: - 나중에 보기 (snoozed threads in the sidebar)

/// The snoozed threads at the foot of the sidebar: a header with their count that folds the list, and under it each
/// thread with the time left until it wakes. A click opens the thread, and Wake brings it back to the list now.
/// Threads hidden until a schedule runs are listed too, with a clock in front of their countdown.
struct CodeSnoozedShelf: View {
    @Bindable var state: MorphAppState
    let onOpen: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("morph.code.snoozedShelf.expanded") private var isExpanded = false
    @State private var listHeight: CGFloat = 0

    /// About five rows; a longer list scrolls inside the section, so the thread list above keeps its room.
    private let maxListHeight: CGFloat = 172

    var body: some View {
        let _ = state.snoozeClockTick
        let threads = state.snoozedCodeThreads
        if !threads.isEmpty {
            VStack(spacing: 0) {
                header(count: threads.count)
                if isExpanded {
                    // The countdowns move once a minute, and only while the list shows.
                    TimelineView(.periodic(from: .now, by: 60)) { timeline in
                        ScrollView {
                            VStack(spacing: 0) {
                                ForEach(threads) { thread in
                                    CodeSnoozedShelfRow(state: state, thread: thread, now: timeline.date, onOpen: onOpen)
                                        #if os(macOS)
                                        .transition(.morphSidebarRow(reduceMotion: reduceMotion))
                                        #endif
                                }
                            }
                            .onGeometryChange(for: CGFloat.self) { proxy in
                                proxy.size.height
                            } action: { height in
                                listHeight = height
                            }
                        }
                        .scrollIndicators(.never)
                        .frame(height: min(max(listHeight, 30), maxListHeight))
                    }
                    .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : AnymorphMotion.fast, value: isExpanded)
            .animation(reduceMotion ? nil : AnymorphMotion.base, value: threads.map(\.id))
        }
    }

    private func header(count: Int) -> some View {
        MorphSidebarRow(
            L("Snoozed"),
            action: { isExpanded.toggle() },
            leading: {
                Image(systemName: "moon.zzz")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .frame(width: 18)
            },
            trailing: {
                Text("\(count)")
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary, tabular: true)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgQuaternary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
                    .accessibilityHidden(true)
            }
        )
        .accessibilityValue(isExpanded ? L("Expanded") : L("Collapsed"))
        .accessibilityIdentifier("code-snoozed-shelf")
    }
}

private struct CodeSnoozedShelfRow: View {
    @Bindable var state: MorphAppState
    let thread: CodeThread
    let now: Date
    let onOpen: () -> Void
    #if os(macOS)
    @State private var isHovered = false
    #endif

    private var linkedSchedule: CodeSchedule? {
        thread.isScheduleSnoozed ? state.codeSchedule(id: thread.snoozedScheduleId) : nil
    }

    /// When the thread comes back, for the tooltip and VoiceOver.
    private var wakeDetail: String {
        if let schedule = linkedSchedule {
            if let next = MorphCodeScheduledView.runTime(schedule.nextRunAt ?? thread.snoozedUntil) {
                return L("%1$@ · runs “%2$@”", next, schedule.title)
            }
            return L("Runs “%@”", schedule.title)
        }
        if thread.isIndefinitelySnoozed {
            return L("Snoozed indefinitely.")
        }
        if let wake = CodeSnooze.wakeDescription(until: thread.snoozedUntilDate, now: now) {
            return L("Wakes %@", wake)
        }
        return L("Snoozed")
    }

    var body: some View {
        let isSelected = state.codeDestination == .threads && state.codeThreadBox(for: thread.id).isSelected
        #if os(macOS)
        let rowHover: Bool? = isHovered
        let showsWake = isHovered
        #else
        let rowHover: Bool? = nil
        let showsWake = false
        #endif
        MorphSidebarRow(
            thread.title,
            isSelected: isSelected,
            externalHover: rowHover,
            action: open,
            leading: { Color.clear.frame(width: 18, height: 1) },
            trailing: {
                if showsWake {
                    wakeButton
                } else {
                    if linkedSchedule != nil {
                        Image(systemName: "clock")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(AnymorphColor.fgQuaternary)
                            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
                            .accessibilityHidden(true)
                    }
                    Text(CodeSnooze.wakeLabel(until: thread.snoozedUntilDate, now: now))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                        .lineLimit(1)
                }
            }
        )
        .accessibilityValue(wakeDetail)
        .help(wakeDetail)
        #if os(macOS)
        .onHover { isInside in
            if isHovered != isInside {
                isHovered = isInside
            }
        }
        #endif
        .contextMenu {
            Button {
                wake()
            } label: {
                Label(L("Wake Now"), systemImage: "sun.max")
            }
            CodeSnoozeNativeMenu(state: state, thread: thread)
            if let schedule = linkedSchedule {
                Divider()
                Button {
                    Task { await state.runCodeScheduleNow(schedule) }
                } label: {
                    Label(L("Run Now"), systemImage: "play")
                }
                Button {
                    state.editCodeSchedule(schedule)
                } label: {
                    Label(L("Edit Schedule"), systemImage: "clock")
                }
            }
            Divider()
            Button {
                Task { await state.archiveCodeThread(id: thread.id, archived: true) }
            } label: {
                Label(L("Archive__v2"), systemImage: "archivebox")
            }
        }
    }

    /// Wake in the countdown's place while the pointer is on the row, in a 12pt-tall slot so the row keeps its height.
    private var wakeButton: some View {
        Color.clear
            .frame(width: 14, height: 12)
            .overlay {
                Button(action: wake) {
                    Image(systemName: "sun.max")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgPrimary)
                        .frame(width: 20, height: 20)
                        .background(
                            RoundedRectangle(cornerRadius: AnymorphRadius.xs, style: .continuous)
                                .fill(AnymorphColor.sidebarSelected)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .help(L("Wake Now"))
                .accessibilityLabel(L("Wake Now"))
            }
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
    }

    private func open() {
        state.prepareSelectCodeThread(thread)
        onOpen()
        Task { await state.selectCodeThread(thread, alreadyPrepared: true) }
    }

    private func wake() {
        Task { await state.wakeCodeThread(id: thread.id) }
    }
}
