import SwiftUI
import MorphCore
import AppKit

/// Morph Code's main macOS window: resizable sidebar on the left, active thread / scheduled view in the center
/// under a slim unified header, and the resizable inspector pane (Git Changes, Terminal, Web Preview) on the right.
public struct MorphRootView: View {
    @Bindable var state: MorphAppState
    @State private var windowWidth: CGFloat = 0
    @State private var isBridgeBannerDismissed = false

    public init(state: MorphAppState) {
        self.state = state
    }

    private var preferredScheme: ColorScheme? {
        switch state.themeMode {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    static let sidebarWidth: CGFloat = 272
    static let mainMinWidth: CGFloat = 420
    static let headerHeight: CGFloat = 40
    /// Room the window's traffic lights take at the top left.
    static let trafficLightsWidth: CGFloat = 72
    static let codeSidebarDefaultWidth: CGFloat = 272
    static let codeInspectorDefaultWidth: CGFloat = 380

    private var sidebarWidth: CGFloat {
        state.codeSidebarWidth
    }

    private var paneWidth: CGFloat {
        state.codeInspectorWidth
    }

    private var macMinWidth: CGFloat {
        let side = state.isSidebarVisible ? sidebarWidth : 0
        let pane = state.isCodeInspectorPresented ? paneWidth : 0
        return side + Self.mainMinWidth + pane
    }

    private var sidebarDragLimit: CGFloat {
        guard windowWidth > 0 else { return 420 }
        let pane = state.isCodeInspectorPresented ? paneWidth : 0
        return max(220, min(420, windowWidth - Self.mainMinWidth - pane))
    }

    private var inspectorDragLimit: CGFloat {
        guard windowWidth > 0 else { return 760 }
        let side = state.isSidebarVisible ? sidebarWidth : 0
        return max(320, min(760, windowWidth - Self.mainMinWidth - side))
    }

    public var body: some View {
        macContent
            .preferredColorScheme(preferredScheme)
            .environment(\.locale, state.effectiveLocale)
            .morphNotices(state)
            .sheet(isPresented: $state.isCommandPalettePresented) {
                CommandPaletteView(state: state)
                    .preferredColorScheme(preferredScheme)
                    .environment(\.locale, state.effectiveLocale)
            }
            .sheet(item: $state.codeScheduleDraft) { draft in
                CodeScheduleEditorSheet(state: state, draft: draft)
                    .preferredColorScheme(preferredScheme)
                    .environment(\.locale, state.effectiveLocale)
            }
            .onOpenURL { url in
                Task { await state.handleIncomingURL(url) }
            }
            .onAppear {
                syncMacAppearance(state.themeMode)
                state.startRealtimeSync()
                MorphNotificationManager.shared.configure(state: state)
                MorphNotificationManager.shared.requestAuthorizationIfNeeded()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if let threadId = state.selectedCodeThread?.id {
                    state.markCodeThreadReadIfViewing(threadId)
                }
            }
            .onChange(of: state.themeMode) { _, mode in
                syncMacAppearance(mode)
            }
    }

    private var macContent: some View {
        HStack(spacing: 0) {
            if state.isSidebarVisible {
                VStack(spacing: 0) {
                    sidebarBar
                    MorphCodeSidebarView(state: state)
                }
                .frame(width: sidebarWidth)
                .background(AnymorphColor.bgSidebar)
                .overlay(alignment: .trailing) {
                    Rectangle().fill(AnymorphColor.strokeLight).frame(width: 1)
                }
                .overlay(alignment: .trailing) {
                    MorphPaneResizeHandle(
                        width: $state.codeSidebarWidth,
                        range: 220...sidebarDragLimit,
                        defaultWidth: Self.codeSidebarDefaultWidth,
                        growsTowardTrailing: true,
                        accessibilityName: "Sidebar width"
                    )
                    .offset(x: MorphPaneResizeHandle.hitWidth / 2)
                }
                .zIndex(2)
            }

            VStack(spacing: 0) {
                mainHeader
                if state.isLocalBridgeOutdated, !isBridgeBannerDismissed {
                    bridgeOutdatedBanner
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                MorphCodeMainArea(state: state)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(minWidth: Self.mainMinWidth, maxWidth: .infinity, maxHeight: .infinity)
            .background(AnymorphColor.bgBase)

            if state.isCodeInspectorPresented {
                MorphCodeInspectorView(state: state)
                    .frame(width: paneWidth)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(AnymorphColor.strokeLight).frame(width: 1)
                    }
                    .overlay(alignment: .leading) {
                        MorphPaneResizeHandle(
                            width: $state.codeInspectorWidth,
                            range: 320...inspectorDragLimit,
                            defaultWidth: Self.codeInspectorDefaultWidth,
                            growsTowardTrailing: false,
                            accessibilityName: "Inspector width"
                        )
                        .offset(x: -MorphPaneResizeHandle.hitWidth / 2)
                    }
                    .zIndex(1)
            }
        }
        .ignoresSafeArea()
        .onChange(of: state.codeDestination) { _, _ in
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
        .overlay {
            settingsDialog
        }
        .animation(AnymorphMotion.base, value: state.isSettingsPresented)
        .morphCodeThreadDialogs(state)
        .morphDialogHost()
        .frame(minWidth: macMinWidth, minHeight: 560)
        .background(AnymorphColor.bgBase)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            windowWidth = width
        }
        .animation(AnymorphMotion.base, value: isBridgeBannerDismissed)
    }

    private var bridgeOutdatedBanner: some View {
        let current = state.localBridgeHealth?.version ?? state.localCodeDaemonVersion ?? "?"
        return HStack(spacing: 10) {
            Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(AnymorphColor.fgSecondary)
            Text("Local morphcode daemon is outdated (v\(current); recommended v\(MorphAppState.minimumSupportedDaemonVersion)+)")
                .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary, tabular: true)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Button(L("Open Harness Settings")) {
                state.openSettings(.harness)
            }
            .morphPill(.secondary, height: 24)
            Button {
                isBridgeBannerDismissed = true
            } label: {
                Image(systemName: "xmark")
            }
            .morphRound(diameter: 24)
            .help(L("Dismiss"))
            .accessibilityLabel(L("Dismiss daemon version banner"))
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 36)
        .background(AnymorphColor.bgGrouped)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AnymorphColor.strokeLight).frame(height: 1)
        }
    }

    private var sidebarBar: some View {
        HStack(spacing: 6) {
            Color.clear.frame(width: Self.trafficLightsWidth - 8, height: 1)
            HStack(spacing: 7) {
                MorphAssistantMark(width: 18)
                Text("Morph Code")
                    .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
            }
            .morphWindowTitlebar()
            Spacer(minLength: 2)
            sidebarToggle
        }
        .padding(.horizontal, 8)
        .frame(height: Self.headerHeight)
        .background {
            Color.clear
                .morphWindowTitlebar()
        }
    }

    private var mainHeader: some View {
        let showsLeadingWindowControls = !state.isSidebarVisible
        return HStack(spacing: 6) {
            if showsLeadingWindowControls {
                Color.clear.frame(width: Self.trafficLightsWidth, height: 1)
                sidebarToggle
            }
            identity
            Spacer(minLength: 8)
            MorphCodeInlineSyncIndicator(state: state)
            if state.codeDestination == .threads, let thread = state.selectedCodeThread {
                MorphCodeHeaderContextRing(state: state, thread: thread)
            }
            detailsToggle
        }
        .padding(.leading, showsLeadingWindowControls ? 4 : 12)
        .padding(.trailing, 10)
        .frame(height: Self.headerHeight)
        .background {
            AnymorphColor.bgBase
                .morphWindowTitlebar()
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(AnymorphColor.strokeLight).frame(height: 1)
        }
    }

    @ViewBuilder
    private var identity: some View {
        let header = state.codeHeader
        HStack(spacing: 2) {
            Text(header.title)
                .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .help(header.context)
                .morphWindowTitlebar()
            if state.codeDestination == .threads, let thread = state.selectedCodeThread {
                if let pr = thread.primaryLinkedPR {
                    CodeLinkedPRBadge(pr: pr)
                        .padding(.trailing, 4)
                }
                MorphCodeThreadActionsMenu(state: state, thread: thread)
            }
        }
    }

    private var sidebarToggle: some View {
        Button {
            state.isSidebarVisible.toggle()
        } label: {
            Image(systemName: "sidebar.left")
        }
        .morphRound(diameter: 28)
        .help(state.isSidebarVisible ? L("Hide Sidebar (⌃⌘S)") : L("Show Sidebar (⌃⌘S)"))
        .accessibilityLabel(state.isSidebarVisible ? L("Hide Sidebar") : L("Show Sidebar"))
    }

    private var detailsToggle: some View {
        let pending = state.pendingCodeApprovalCount
        return Button {
            state.isCodeInspectorPresented.toggle()
        } label: {
            Image(systemName: "sidebar.right")
        }
        .morphRound(diameter: 28)
        .overlay(alignment: .topTrailing) {
            if !state.isCodeInspectorPresented, pending > 0 {
                MorphCountBadge(pending)
                    .offset(x: 4, y: -1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .help(state.isCodeInspectorPresented ? L("Close Inspector (⌘J)") : L("Open Inspector (⌘J)"))
        .accessibilityLabel(pending == 0 ? L("Inspector") : L("Inspector, %@ pending approvals", pending))
    }

    @ViewBuilder
    private var settingsDialog: some View {
        if state.isSettingsPresented {
            ZStack {
                AnymorphColor.scrim
                    .ignoresSafeArea()
                    .onTapGesture { state.isSettingsPresented = false }
                SettingsView(state: state)
                    .frame(maxWidth: 880, maxHeight: 640)
                    .background(AnymorphColor.bgBase)
                    .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.round, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: AnymorphRadius.round, style: .continuous)
                            .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(0.18), radius: 40, x: 0, y: 16)
                    .padding(.horizontal, 40)
                    .padding(.vertical, 44)
            }
            .transition(.opacity)
        }
    }

    private func syncMacAppearance(_ mode: MorphThemeMode) {
        switch mode {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

/// Shows the app's current notice as a toast at the top of a window, under the header.
private struct MorphNoticeHost: ViewModifier {
    @Bindable var state: MorphAppState

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let notice = state.notice {
                    MorphNoticeToast(text: notice.text, isError: notice.kind == .error) {
                        state.notice = nil
                    }
                    .frame(maxWidth: 520)
                    .padding(.top, 22)
                    .padding(.horizontal, 16)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .id(notice.id)
                }
            }
            .animation(AnymorphMotion.base, value: state.notice?.id)
            .task(id: state.notice?.id) {
                guard let notice = state.notice else { return }
                try? await Task.sleep(for: .seconds(notice.kind == .error ? 8 : 3))
                if state.notice?.id == notice.id {
                    state.notice = nil
                }
            }
    }
}

public extension View {
    func morphNotices(_ state: MorphAppState) -> some View {
        modifier(MorphNoticeHost(state: state))
    }
}

/// A 6 pt hit target over a pane's 1 pt divider. Dragging it resizes the pane, and a double click resets its default width.
private struct MorphPaneResizeHandle: View {
    static let hitWidth: CGFloat = 6

    @Binding var width: CGFloat
    let range: ClosedRange<CGFloat>
    let defaultWidth: CGFloat
    let growsTowardTrailing: Bool
    let accessibilityName: String

    @State private var dragStartWidth: CGFloat?
    @State private var isHovering = false
    @State private var isCursorPushed = false

    var body: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: Self.hitWidth)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .overlay {
                Rectangle()
                    .fill(AnymorphColor.strokeBase)
                    .frame(width: 2)
                    .opacity(isHovering || dragStartWidth != nil ? 1 : 0)
                    .animation(AnymorphMotion.fast, value: isHovering || dragStartWidth != nil)
                    .allowsHitTesting(false)
            }
            .onHover { inside in
                isHovering = inside
                updateCursor()
            }
            .onTapGesture(count: 2) {
                withAnimation(AnymorphMotion.base) {
                    width = clamp(defaultWidth)
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = dragStartWidth ?? width
                        if dragStartWidth == nil {
                            dragStartWidth = start
                            updateCursor()
                        }
                        let delta = growsTowardTrailing ? value.translation.width : -value.translation.width
                        let next = clamp(start + delta).rounded()
                        if next != width {
                            width = next
                        }
                    }
                    .onEnded { _ in
                        dragStartWidth = nil
                        updateCursor()
                    }
            )
            .onDisappear {
                if isCursorPushed {
                    NSCursor.pop()
                    isCursorPushed = false
                }
            }
            .accessibilityElement()
            .accessibilityLabel(accessibilityName)
            .accessibilityValue("\(Int(width)) points")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: width = clamp(width + 20)
                case .decrement: width = clamp(width - 20)
                @unknown default: break
                }
            }
            .help(L("Drag to resize · Double-click to reset"))
    }

    private func clamp(_ value: CGFloat) -> CGFloat {
        min(range.upperBound, max(range.lowerBound, value))
    }

    private func updateCursor() {
        let wantsCursor = isHovering || dragStartWidth != nil
        if wantsCursor, !isCursorPushed {
            NSCursor.resizeLeftRight.push()
            isCursorPushed = true
        } else if !wantsCursor, isCursorPushed {
            NSCursor.pop()
            isCursorPushed = false
        }
    }
}

/// Keeps visited layers mounted in a `ZStack` so switching inspector tabs or code views swaps
/// the visible layer immediately without tearing down or recreating `WKWebView`, terminal, or `NSTextView` trees.
struct MorphKeepAliveStack<Key: Hashable & Sendable, Content: View>: View {
    let active: Key
    let items: [Key]
    @ViewBuilder let content: (Key) -> Content
    @State private var visited: Set<Key>

    init(
        active: Key,
        items: [Key],
        @ViewBuilder content: @escaping (Key) -> Content
    ) {
        self.active = active
        self.items = items
        self.content = content
        self._visited = State(initialValue: [active])
    }

    var body: some View {
        ZStack {
            ForEach(items, id: \.self) { item in
                if visited.contains(item) || item == active {
                    let isItemActive = item == active
                    content(item)
                        .opacity(isItemActive ? 1 : 0)
                        .allowsHitTesting(isItemActive)
                        .disabled(!isItemActive)
                        .accessibilityHidden(!isItemActive)
                        .zIndex(isItemActive ? 1 : 0)
                }
            }
        }
        .animation(nil, value: active)
        .onChange(of: active) { _, newValue in
            visited.insert(newValue)
        }
    }
}
