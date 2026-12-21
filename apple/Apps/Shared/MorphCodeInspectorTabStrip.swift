import SwiftUI
import MorphCore
#if os(macOS)
import AppKit
#endif

#if os(iOS)
extension EnvironmentValues {
    @Entry var morphInspectorDetent: Binding<PresentationDetent>? = nil
}
#endif

// MARK: - Tab strip
//
// The right panel's top bar: the thread's tabs, the way Codex's and Antigravity's side panels show them, with + right
// beside the last tab to open a New Tab launcher, then the developer view, full view and close. A tab closes with its ×
// or ⌘W, reorders by dragging, and pins or closes others from its menu. A file shown from the files tree is a preview
// (in italics) that the next one replaces, until it is kept by double-clicking it.

struct MorphCodeInspectorTabStrip: View {
    @Bindable var state: MorphAppState
    @Binding var showDeveloperInspector: Bool
    var leadingInset: CGFloat = 0
    #if os(iOS)
    @Environment(\.morphInspectorDetent) private var inspectorDetent
    #endif
    @State private var dropTargetId: String?
    @State private var stripContentWidth: CGFloat = 0

    /// On a Mac the top bar matches the thread's header beside it, so their bottom lines run as one.
    private static var height: CGFloat {
        #if os(macOS)
        MorphRootView.headerHeight
        #else
        52
        #endif
    }

    private static let edgeFade: CGFloat = 8

    /// Brings the tab showing into view once the strip has laid out a tab that just opened.
    private func scrollToActive(_ proxy: ScrollViewProxy, animated: Bool) {
        guard let id = state.codeInspectorTabs.activeId else { return }
        Task { @MainActor in
            await Task.yield()
            if animated {
                withAnimation(AnymorphMotion.fast) { proxy.scrollTo(id) }
            } else {
                proxy.scrollTo(id)
            }
        }
    }

    var body: some View {
        let tabs = state.codeInspectorTabs
        let isEmptyLauncher = tabs.isEmpty
        let hasContentTabs = tabs.hasContentTabs
        let showsNewTabButton = hasContentTabs && tabs.first(.launcher) == nil
        HStack(spacing: 6) {
            HStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        HStack(spacing: 2) {
                            if isEmptyLauncher {
                                // The launcher stands as a New Tab until a tab opens; the panel's × or ⌘W closes it.
                                MorphCodeInspectorTabChip(
                                    title: L("New Tab"),
                                    detail: nil,
                                    icon: CodeInspectorTabKind.launcher.systemImage,
                                    tint: nil,
                                    isActive: true,
                                    isPinned: false,
                                    isPreview: false,
                                    isRunning: false,
                                    isDropTarget: false,
                                    onSelect: {},
                                    onKeep: {},
                                    onClose: nil
                                ) {
                                    EmptyView()
                                }
                            }
                            ForEach(tabs.tabs) { tab in
                                chip(tab, in: tabs)
                                    .id(tab.id)
                            }
                        }
                        .padding(.vertical, 2)
                        // Room for the edge fades, so a strip that fits shows its first and last tab whole.
                        .padding(.horizontal, Self.edgeFade)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                            if abs(stripContentWidth - width) > 0.5 {
                                stripContentWidth = width
                            }
                        }
                    }
                    .scrollIndicators(.never)
                    .mask {
                        HStack(spacing: 0) {
                            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                                .frame(width: Self.edgeFade)
                            Rectangle()
                            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: Self.edgeFade)
                        }
                    }
                    .onAppear {
                        scrollToActive(proxy, animated: false)
                    }
                    .onChange(of: tabs.activeId) { _, _ in
                        scrollToActive(proxy, animated: true)
                    }
                    .onChange(of: tabs.count) { _, _ in
                        scrollToActive(proxy, animated: true)
                    }
                }
                .frame(maxWidth: stripContentWidth > 0 ? stripContentWidth : nil)
                .layoutPriority(0)
                .padding(.leading, -Self.edgeFade)

                if showsNewTabButton {
                    newTabButton
                        .padding(.leading, -4)
                        .layoutPriority(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if hasContentTabs {
                Button {
                    withAnimation(AnymorphMotion.fast) {
                        showDeveloperInspector.toggle()
                    }
                } label: {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(showDeveloperInspector ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                }
                .anymorphButton(size: .inline, appearance: showDeveloperInspector ? .light : .ghost, iconOnly: true)
                .help(showDeveloperInspector ? L("Hide Developer View") : L("Show Developer View"))
                .accessibilityLabel(L("Developer View"))
                .accessibilityAddTraits(showDeveloperInspector ? .isSelected : [])
            }

            #if os(macOS)
            let isFull = state.codeInspectorLayout == .full
            Button {
                state.toggleCodeInspectorFullView()
            } label: {
                Image(systemName: isFull ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(isFull ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
            }
            .anymorphButton(size: .inline, appearance: isFull ? .light : .ghost, iconOnly: true)
            .help(isFull ? L("Exit Full View (⇧⌘F)") : L("Full View (⇧⌘F)"))
            .accessibilityLabel(isFull ? L("Exit Full View") : L("Full View"))
            .accessibilityAddTraits(isFull ? .isSelected : [])
            #else
            if let inspectorDetent {
                let expanded = inspectorDetent.wrappedValue == .large
                Button {
                    withAnimation(AnymorphMotion.base) {
                        inspectorDetent.wrappedValue = expanded ? .medium : .large
                    }
                } label: {
                    Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 13, weight: .medium))
                }
                .morphRound(diameter: 32)
                .accessibilityLabel(expanded ? L("Exit Full View") : L("Full View"))
                .accessibilityIdentifier("code.inspector.expand")
            }
            #endif

            Button {
                state.isCodeInspectorPresented = false
            } label: {
                MorphLucideIcon(.x, size: 13)
            }
            #if os(macOS)
            .morphRound(diameter: 26)
            .help(L("Hide Tabs (⌥⌘B)"))
            #else
            .morphRound(diameter: 32)
            #endif
            .accessibilityLabel(L("Close Panel"))
        }
        .padding(.leading, 10 + leadingInset)
        .padding(.trailing, 14)
        .frame(height: Self.height)
        .background {
            AnymorphColor.bgBase
                .morphWindowTitlebar()
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(AnymorphColor.strokeLight).frame(height: 1)
        }
    }

    private var newTabButton: some View {
        Button {
            state.openCodeInspectorLauncherTab()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 11, weight: .medium))
        }
        .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
        .fixedSize()
        .help(L("New Tab"))
        .accessibilityLabel(L("New Tab"))
        .accessibilityIdentifier("code-inspector-new-tab")
    }

    private func chip(_ tab: CodeInspectorTab, in tabs: CodeInspectorTabList) -> some View {
        let index = tabs.index(of: tab.id) ?? 0
        let unpinnedRight = tabs.tabs[(index + 1)...].contains { !$0.isPinned }
        let othersClosable = tabs.tabs.contains { $0.id != tab.id && !$0.isPinned }
        let isSoleLauncher = tab.kind == .launcher && tabs.count == 1
        let fileKind: MorphFileViewerKind? = (tab.kind == .file)
            ? tab.file.map { state.codeInspectorFileContent(for: $0).item.initialKind }
            : nil
        return MorphCodeInspectorTabChip(
            title: state.codeInspectorTabTitle(tab, developerView: showDeveloperInspector),
            detail: detail(for: tab),
            icon: icon(for: tab, fileKind: fileKind),
            tint: tint(for: tab, fileKind: fileKind),
            isActive: tab.id == tabs.activeId,
            isPinned: tab.isPinned,
            isPreview: tab.isPreview,
            isRunning: isRunning(tab),
            isDropTarget: dropTargetId == tab.id,
            onSelect: { state.activateCodeInspectorTab(tab.id) },
            onKeep: { state.keepCodeInspectorTab(tab.id) },
            onClose: isSoleLauncher ? nil : { state.closeCodeInspectorTab(tab.id) }
        ) {
            Button(L("Close Tab")) { state.closeCodeInspectorTab(tab.id) }
            Button(L("Close Other Tabs")) { state.closeOtherCodeInspectorTabs(keeping: tab.id) }
                .disabled(!othersClosable)
            Button(L("Close Tabs to the Right")) { state.closeCodeInspectorTabsToRight(of: tab.id) }
                .disabled(!unpinnedRight)
            Button(L("Close All Tabs")) { state.closeAllCodeInspectorTabs() }
            if tab.kind != .launcher {
                Divider()
                Button(tab.isPinned ? L("Unpin Tab") : L("Pin Tab")) {
                    state.setCodeInspectorTabPinned(!tab.isPinned, id: tab.id)
                }
                if tab.isPreview {
                    Button(L("Keep Open")) { state.keepCodeInspectorTab(tab.id) }
                }
            }
            #if os(macOS)
            if tab.kind == .file, let path = tab.file?.localPath {
                Divider()
                Button(L("Reveal in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
            }
            if tab.kind == .browser, let url = tab.url, let link = URL(string: url) {
                Divider()
                Button(L("Open in External Browser")) { NSWorkspace.shared.open(link) }
                Button(L("Copy Link")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url, forType: .string)
                }
            }
            #endif
        }
        .draggable(tab.id)
        .dropDestination(for: String.self) { ids, _ in
            guard let id = ids.first, id != tab.id, let target = state.codeInspectorTabs.index(of: tab.id) else {
                return false
            }
            state.moveCodeInspectorTab(id, to: target)
            return true
        } isTargeted: { targeted in
            if targeted {
                dropTargetId = tab.id
            } else if dropTargetId == tab.id {
                dropTargetId = nil
            }
        }
    }

    private func icon(for tab: CodeInspectorTab, fileKind: MorphFileViewerKind?) -> String {
        if let fileKind {
            return MorphCodeFilePane.icon(for: fileKind)
        }
        if tab.kind == .terminal, tab.id.hasPrefix(MorphAppState.codeDevServerTabPrefix) {
            return "play.circle"
        }
        return tab.kind.systemImage
    }

    private func tint(for tab: CodeInspectorTab, fileKind: MorphFileViewerKind?) -> Color? {
        guard let fileKind else { return nil }
        return MorphCodeFilePane.tint(for: fileKind)
    }

    /// What the tab's hover help adds: a file's path, a page's address.
    private func detail(for tab: CodeInspectorTab) -> String? {
        switch tab.kind {
        case .file: return tab.file?.path ?? tab.file?.localPath
        case .browser: return tab.url
        case .subagent: return tab.title
        default: return nil
        }
    }

    /// A terminal whose shell runs, a side chat answering, or a running subagent shows a dot.
    private func isRunning(_ tab: CodeInspectorTab) -> Bool {
        switch tab.kind {
        case .terminal:
            guard let projectId = state.codeInspectorContext.projectId else { return false }
            let key = state.codeTerminalSessionKey(forTabId: tab.id, projectId: projectId, threadId: state.selectedCodeThreadId)
            return state.codeTerminalSessions[key]?.running == true
        case .sideChat:
            return tab.sideChatId.map { state.codeThreadBox(for: $0).hasLiveRun } ?? false
        case .subagent:
            return state.isCodeSubagentTabRunning(tab, parentThreadId: state.selectedCodeThreadId)
        default:
            return false
        }
    }
}

private struct MorphCodeInspectorTabChip<MenuItems: View>: View {
    let title: String
    let detail: String?
    let icon: String
    let tint: Color?
    let isActive: Bool
    let isPinned: Bool
    let isPreview: Bool
    let isRunning: Bool
    let isDropTarget: Bool
    let onSelect: () -> Void
    let onKeep: () -> Void
    let onClose: (() -> Void)?
    @ViewBuilder let menu: () -> MenuItems
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
        let canClose = onClose != nil && !isPinned
        let showsClose = canClose && (isActive || hovered)
        HStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(tint ?? (isActive ? AnymorphColor.fgSecondary : AnymorphColor.fgTertiary))
                    .frame(width: 13, height: 13)
                if isRunning {
                    Circle()
                        .fill(AnymorphColor.fgPrimary)
                        .frame(width: 5, height: 5)
                        .overlay(Circle().strokeBorder(AnymorphColor.bgBase, lineWidth: 1))
                        .offset(x: 2, y: -2)
                }
            }
            if !isPinned {
                Text(title)
                    .anymorphText(.caption, weight: isActive ? .emphasis : .base, holdingWidthAt: .emphasis, color: isActive ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                    .italic(isPreview)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 140, alignment: .leading)
            }
        }
        .padding(.leading, isPinned ? 8 : 9)
        // The active tab keeps room for its close button; another tab shows it over its name only while hovered,
        // so tabs sit side by side without gaps.
        .padding(.trailing, isPinned ? 8 : (canClose && isActive ? 24 : 10))
        .fixedSize(horizontal: true, vertical: false)
        .frame(height: 26)
        .background(shape.fill(isActive ? AnymorphColor.bgSurface : (hovered ? AnymorphColor.bgSubtle : Color.clear)))
        .overlay(alignment: .leading) {
            if isDropTarget {
                Rectangle()
                    .fill(AnymorphColor.fgSecondary)
                    .frame(width: 2)
                    .offset(x: -2)
            }
        }
        .overlay(alignment: .trailing) {
            if showsClose, let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                        .frame(width: 16, height: 16)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(isActive ? Color.clear : AnymorphColor.bgGrouped)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .padding(.trailing, 5)
                .help(L("Close Tab (⌘W)"))
                .accessibilityLabel(L("Close Tab"))
            }
        }
        .contentShape(shape)
        .onTapGesture(count: 2, perform: onKeep)
        .simultaneousGesture(TapGesture().onEnded(onSelect))
        .onHover { hovered = $0 }
        .help(detail.map { "\(title)\n\($0)" } ?? title)
        .contextMenu(menuItems: menu)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
        .modifier(OptionalCloseTabAccessibilityAction(onClose: onClose))
    }
}

private struct OptionalCloseTabAccessibilityAction: ViewModifier {
    let onClose: (() -> Void)?

    func body(content: Content) -> some View {
        if let onClose {
            content.accessibilityAction(named: L("Close Tab"), onClose)
        } else {
            content
        }
    }
}

// MARK: - Tab deck

/// The tabs' contents: the tab showing, and the few shown before it kept mounted behind it so switching back to a
/// terminal or a page is instant. Older tabs unmount and mount again when shown; their shells keep running.
///
/// Inactive tabs (and all tabs while `isContainerVisible` is false) receive a paused `MorphTabPaneVisibility` token
/// and an `Equatable` freeze boundary so switching threads or tabs never re-evaluates parked panes.
struct MorphCodeInspectorTabDeck<ContextKey: Equatable & Sendable, Content: View>: View {
    let activeId: String?
    let isContainerVisible: Bool
    let contextKey: ContextKey
    let tabs: [CodeInspectorTab]
    @ViewBuilder let content: (CodeInspectorTab, Bool) -> Content
    @Environment(\.morphTabPaneVisibility) private var parentPaneVisibility
    @State private var deck = MorphBoundedKeepAliveDeck<String>(capacity: MorphAppState.maxMountedCodeInspectorTabs + 1)
    @State private var visibilityStore = MorphTabPaneVisibilityStore<String>()

    var body: some View {
        let mounted = deck.effectiveMountedKeys(active: activeId)
        ZStack {
            ForEach(mounted, id: \.self) { id in
                if let tab = tabs.first(where: { $0.id == id }) {
                    let isActive = isContainerVisible && (id == activeId)
                    let itemVisibility = visibilityStore.token(
                        for: id,
                        isActive: isActive,
                        parent: parentPaneVisibility
                    )
                    MorphCodeInspectorTabSlot(
                        tab: tab,
                        isActive: isActive,
                        contextKey: contextKey,
                        content: content
                    )
                    .equatable()
                    .environment(\.morphTabPaneVisibility, itemVisibility)
                    .opacity(id == activeId ? 1 : 0)
                    .allowsHitTesting(isActive)
                    .accessibilityHidden(!isActive)
                    #if os(macOS)
                    .offset(x: id == activeId ? 0 : -100_000)
                    #endif
                    .zIndex(id == activeId ? 1 : 0)
                }
            }
        }
        #if os(macOS)
        .clipped()
        #endif
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(nil, value: activeId)
        .onAppear {
            if let activeId { deck.recordVisit(activeId) }
            visibilityStore.syncVisibility(
                activeKey: activeId,
                isContainerVisible: isContainerVisible,
                parent: parentPaneVisibility
            )
        }
        .onChange(of: activeId) { _, id in
            if let id { deck.recordVisit(id) }
            visibilityStore.syncVisibility(
                activeKey: id,
                isContainerVisible: isContainerVisible,
                parent: parentPaneVisibility
            )
        }
        .onChange(of: isContainerVisible) { _, visible in
            visibilityStore.syncVisibility(
                activeKey: activeId,
                isContainerVisible: visible,
                parent: parentPaneVisibility
            )
        }
        .onChange(of: tabs.map(\.id)) { _, ids in
            let valid = Set(ids)
            deck.prune(keeping: valid, active: activeId)
            visibilityStore.prune(keeping: valid)
        }
    }
}

private struct MorphCodeInspectorTabSlot<ContextKey: Equatable & Sendable, Content: View>: View, Equatable {
    let tab: CodeInspectorTab
    let isActive: Bool
    let contextKey: ContextKey
    let content: (CodeInspectorTab, Bool) -> Content

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        if !lhs.isActive && !rhs.isActive {
            return lhs.tab == rhs.tab
        }
        return lhs.tab == rhs.tab
            && lhs.isActive == rhs.isActive
            && lhs.contextKey == rhs.contextKey
    }

    var body: some View {
        content(tab, isActive)
    }
}
