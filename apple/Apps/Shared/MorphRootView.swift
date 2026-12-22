import SwiftUI
import MorphCore
import AppKit

/// Morph Code's main macOS window: resizable sidebar on the left, active thread / scheduled view in the center
/// under a slim floating header, and the resizable tabbed inspector pane (Changes, Files, Terminal, Web Preview,
/// Side Chat) on the right or in full view (`⇧⌘F`). Settings opens as a dialog over the window.
public struct MorphRootView: View {
    @Bindable var state: MorphAppState
    @Environment(\.openWindow) private var openWindow

    public init(state: MorphAppState) {
        self.state = state
    }

    static let sidebarWidth: CGFloat = 272
    static let mainMinWidth: CGFloat = 420
    static let headerHeight: CGFloat = CGFloat(MacTrafficLightLayout.defaultHeaderHeight)
    /// Room the window's traffic lights take at the top left.
    static let trafficLightsWidth: CGFloat = CGFloat(MacTrafficLightLayout.defaultReservedLeadingWidth)
    /// Morph Code default pane widths, which a double click on a divider goes back to.
    static let codeSidebarDefaultWidth: CGFloat = 272
    static let codeInspectorDefaultWidth: CGFloat = 380
    static let bridgeOutdatedBannerHeight: CGFloat = 36
    static let sidebarToggleSize: CGFloat = 28

    public var body: some View {
        MorphMacWindowShell(state: state)
            .environment(\.morphOpenCodeThreadWindow) { threadId in
                openWindow(id: "code-thread", value: threadId)
            }
            .overlay {
                MorphSettingsDialogOverlay(state: state)
            }
            // Renames and confirmations show over the whole window, settings included.
            .morphDialogHost()
            .environment(\.locale, state.effectiveLocale)
            .morphNotices(state, usesMainCodeTopBannerOffset: true, hideWhenCodeArchivePresented: true)
            .sheet(isPresented: $state.isCommandPalettePresented) {
                CommandPaletteView(state: state)
                    .environment(\.locale, state.effectiveLocale)
            }
            .sheet(isPresented: $state.isCodeFileSearchPresented) {
                MorphCodeFileSearchSheet(state: state)
                    .environment(\.locale, state.effectiveLocale)
            }
            .sheet(item: $state.codeScheduleDraft) { draft in
                CodeScheduleEditorSheet(state: state, draft: draft)
                    .environment(\.locale, state.effectiveLocale)
            }
            .sheet(item: $state.codeWorkflowDraft) { draft in
                CodeWorkflowEditorSheet(state: state, draft: draft)
                    .environment(\.locale, state.effectiveLocale)
            }
            .sheet(item: $state.codeSmartSnoozeThread) { thread in
                CodeSmartSnoozeSheet(state: state, thread: thread)
                    .environment(\.locale, state.effectiveLocale)
            }
            .sheet(isPresented: $state.isPickingCodeFolder) {
                MorphMacFolderPicker(state: state) { path in
                    state.isPickingCodeFolder = false
                    Task { await state.addCodeProject(folder: path) }
                } onCancel: {
                    state.isPickingCodeFolder = false
                }
                .environment(\.locale, state.effectiveLocale)
            }
            .onOpenURL { url in
                Task { await state.handleIncomingURL(url) }
            }
            .background {
                MorphRootSideEffectsScope(state: state)
                MorphRootFocusedThreadScope(state: state)
            }
    }
}

/// Shows the app's current notice as a toast at the top of a window, under the header.
/// Info notices fade after 3 seconds and errors after 8, unless closed sooner or given their own time, as an Undo
/// notice is. A turn's error also stays in its thread.
///
/// All `@Observable` reads (`notice`, `codeTopBannerNoticeOffset`, `isCodeArchivePresented`) live inside
/// `MorphNoticeOverlayView` so attaching `.morphNotices` never invalidates the hosted shell.
private struct MorphNoticeHost: ViewModifier {
    let state: MorphAppState
    let extraTopPadding: CGFloat
    let isMainWindow: Bool
    /// False while a sheet covers this window and shows the notice itself, so it is not drawn twice.
    let showsNotice: Bool
    let hideWhenCodeArchivePresented: Bool

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                MorphNoticeOverlayView(
                    state: state,
                    extraTopPadding: extraTopPadding,
                    isMainWindow: isMainWindow,
                    showsNotice: showsNotice,
                    hideWhenCodeArchivePresented: hideWhenCodeArchivePresented
                )
            }
    }
}

private struct MorphNoticeOverlayView: View {
    @Bindable var state: MorphAppState
    let extraTopPadding: CGFloat
    let isMainWindow: Bool
    let showsNotice: Bool
    let hideWhenCodeArchivePresented: Bool

    private var isVisible: Bool {
        guard showsNotice else { return false }
        if hideWhenCodeArchivePresented && state.isCodeArchivePresented {
            return false
        }
        return true
    }

    private var topPadding: CGFloat {
        let dynamicExtra = isMainWindow ? state.codeTopBannerNoticeOffset : extraTopPadding
        return MorphRootView.headerHeight + 8 + dynamicExtra
    }

    var body: some View {
        let notice = state.notice
        Group {
            if isVisible, let notice {
                let currentTopPadding = topPadding
                MorphNoticeToast(
                    text: notice.text,
                    isError: notice.kind == .error,
                    actionTitle: notice.action?.title,
                    actionHint: notice.action?.shortcutHint,
                    onAction: notice.action?.perform
                ) {
                    state.notice = nil
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .id(notice.id)
                .frame(maxWidth: 520)
                .padding(.top, currentTopPadding)
                .padding(.horizontal, 16)
                .animation(AnymorphMotion.fast, value: currentTopPadding)
            }
        }
        .animation(AnymorphMotion.base, value: notice?.id)
        .task(id: notice?.id) {
            guard let notice = state.notice else { return }
            // A cancelled timer must not dismiss a new Undo notice before its own timer starts.
            do {
                try await Task.sleep(for: .seconds(notice.duration ?? (notice.kind == .error ? 8 : 3)))
            } catch { return }
            if state.notice?.id == notice.id {
                state.notice = nil
            }
        }
    }
}

public extension View {
    /// `showsNotice` false leaves the notice to a sheet over this window that hosts notices of its own.
    func morphNotices(
        _ state: MorphAppState,
        extraTopPadding: CGFloat = 0,
        usesMainCodeTopBannerOffset: Bool = false,
        showsNotice: Bool = true,
        hideWhenCodeArchivePresented: Bool = false
    ) -> some View {
        modifier(MorphNoticeHost(
            state: state,
            extraTopPadding: extraTopPadding,
            isMainWindow: usesMainCodeTopBannerOffset,
            showsNotice: showsNotice,
            hideWhenCodeArchivePresented: hideWhenCodeArchivePresented
        ))
    }
}

/// Soft top fade backdrop for macOS floating main-window and secondary-thread headers.
/// Falls back to an opaque `bgBase` plate with a 1 px hairline under Reduce Transparency or when a solid strip
/// (such as the outdated-bridge banner) attaches below.
struct MorphMacHeaderFadeOverlay: View {
    var headerHeight: CGFloat = MorphRootView.headerHeight
    var opaqueBackdrop: Bool = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let fade = MorphMacHeaderFade.resolve(
            headerHeight: Double(headerHeight),
            opaqueFallback: opaqueBackdrop || reduceTransparency
        )
        if fade.isVisible {
            VStack(spacing: 0) {
                LinearGradient(
                    stops: fade.stops.map {
                        Gradient.Stop(color: AnymorphColor.bgBase.opacity($0.opacity), location: $0.location)
                    },
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: fade.totalHeight)
                .overlay(alignment: .bottom) {
                    if fade.showsBottomHairline {
                        Rectangle().fill(AnymorphColor.strokeLight).frame(height: 1)
                    }
                }
                Spacer(minLength: 0)
            }
            .allowsHitTesting(false)
        }
    }
}

@MainActor
private enum MorphMacColumnMetrics {
    static func isInspectorSidePaneOpen(for state: MorphAppState) -> Bool {
        state.isCodeInspectorPresented && !state.isCodeInspectorFullView
    }

    static func effectiveSidebarWidth(for state: MorphAppState, windowWidth: CGFloat) -> CGFloat {
        guard windowWidth > 0 else { return state.codeSidebarWidth }
        let pane: CGFloat = isInspectorSidePaneOpen(for: state) ? MorphMacWindowLayout.minInspectorWidth : 0
        let maxFit = max(MorphMacWindowLayout.minSidebarWidth, windowWidth - MorphRootView.mainMinWidth - pane)
        return min(state.codeSidebarWidth, maxFit)
    }

    static func effectiveInspectorWidth(for state: MorphAppState, windowWidth: CGFloat) -> CGFloat {
        let sideWidth = effectiveSidebarWidth(for: state, windowWidth: windowWidth)
        return MorphMacWindowLayout.effectiveCodeInspectorWidth(
            preferred: state.codeInspectorWidth,
            windowWidth: windowWidth,
            isSidebarVisible: state.isSidebarVisible,
            sidebarWidth: sideWidth
        )
    }
}

/// Keep interactive column widths local to this window, apart from the saved layout.
@MainActor
@Observable
private final class MorphMacWindowWidthState {
    var width: CGFloat = 0
    var sidebarPreview: CGFloat?
    var detailPreview: CGFloat?

    // While the divider moves, slide and clip the existing hosts instead of reflowing
    // the transcript for every pointer sample. Keep header controls live.
    func heldMainWidth(for state: MorphAppState) -> CGFloat? {
        guard sidebarPreview != nil || detailPreview != nil, width > 0 else { return nil }
        let side = state.isSidebarVisible ? MorphMacColumnMetrics.effectiveSidebarWidth(for: state, windowWidth: width) : 0
        let pane = MorphMacColumnMetrics.isInspectorSidePaneOpen(for: state)
            ? MorphMacColumnMetrics.effectiveInspectorWidth(for: state, windowWidth: width)
            : 0
        return max(MorphRootView.mainMinWidth, width - side - pane)
    }
}

/// Isolates the macOS settings overlay observation (`isSettingsPresented`) from `MorphRootView.body`.
private struct MorphSettingsDialogOverlay: View {
    @Bindable var state: MorphAppState

    var body: some View {
        ZStack {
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
                .onAppear {
                    MorphQuoteButton.shared.hide(for: nil)
                    MorphMacCursorOcclusion.reconcileKeyWindowCursor(overlayAppeared: true)
                }
                .onDisappear {
                    MorphMacCursorOcclusion.reconcileKeyWindowCursor(overlayAppeared: false)
                }
            }
        }
        .animation(AnymorphMotion.base, value: state.isSettingsPresented)
    }
}

/// Isolated macOS three-column window shell. Neither `MorphRootView.body` nor `MorphMacWindowShell.body`
/// observes live `windowWidth`, thread selection, or inspector toggles during normal interaction.
private struct MorphMacWindowShell: View {
    @Bindable var state: MorphAppState
    @State private var widthState = MorphMacWindowWidthState()
    @State private var hostWindow = MorphWeakWindowBox()
    @State private var isWindowFullScreen = false
    /// The outdated-bridge strip was closed for this session.
    @State private var isBridgeBannerDismissed = false

    var body: some View {
        HStack(spacing: 0) {
            MorphMacSidebarColumnScope(
                state: state,
                widthState: widthState,
                isWindowFullScreen: isWindowFullScreen
            )
            MorphMacMainColumnScope(
                state: state,
                widthState: widthState,
                isWindowFullScreen: isWindowFullScreen,
                isBridgeBannerDismissed: $isBridgeBannerDismissed
            )
            MorphMacCodeInspectorColumnScope(
                state: state,
                widthState: widthState
            )
        }
        .ignoresSafeArea()
        .background {
            MorphWindowReader(box: hostWindow)
            MorphMacWindowSideEffectsScope(state: state, widthState: widthState)
        }
        .onAppear { isWindowFullScreen = hostWindow.window?.styleMask.contains(.fullScreen) == true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { note in
            if note.object as? NSWindow === hostWindow.window { isWindowFullScreen = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            if note.object as? NSWindow === hostWindow.window { isWindowFullScreen = false }
        }
        .morphCodeThreadDialogs(state)
        .modifier(MorphMacWindowMinWidthModifier(state: state))
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            if abs(widthState.width - width) > 0.5 {
                widthState.width = width
            }
        }
    }
}

private struct MorphMacWindowMinWidthModifier: ViewModifier {
    let state: MorphAppState

    func body(content: Content) -> some View {
        let isRightPanePresented = MorphMacColumnMetrics.isInspectorSidePaneOpen(for: state)
        let minWidth = MorphMacWindowLayout.windowMinWidth(
            isSidebarVisible: state.isSidebarVisible,
            isChatActive: false,
            isRightPanePresented: isRightPanePresented,
            isCodeMode: true
        )
        content.frame(minWidth: minWidth, minHeight: 560)
    }
}

/// Zero-size macOS window side-effect observer isolating `windowWidth`, narrow-window sidebar auto-fold,
/// and `codeDestination` first-responder clearing from the root window layout.
private struct MorphMacWindowSideEffectsScope: View {
    let state: MorphAppState
    let widthState: MorphMacWindowWidthState

    private var windowWidth: CGFloat { widthState.width }
    private var sidebarWidth: CGFloat { MorphMacColumnMetrics.effectiveSidebarWidth(for: state, windowWidth: windowWidth) }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onChange(of: state.codeDestination) { _, _ in
                NSApp.keyWindow?.makeFirstResponder(nil)
            }
            .onChange(of: state.isCodeInspectorPresented) { _, isOpen in
                if isOpen,
                   MorphMacWindowLayout.shouldFoldSidebarWhenOpeningCodeInspector(
                       windowWidth: windowWidth,
                       sidebarWidth: sidebarWidth
                   ) {
                    state.isSidebarVisible = false
                }
            }
    }
}

private struct MorphMacSidebarColumnScope: View {
    @Bindable var state: MorphAppState
    @Bindable var widthState: MorphMacWindowWidthState
    let isWindowFullScreen: Bool

    private var sidebarWidth: CGFloat {
        MorphMacColumnMetrics.effectiveSidebarWidth(for: state, windowWidth: widthState.width)
    }

    private var sidebarDragLimit: CGFloat {
        let w = widthState.width
        guard w > 0 else { return 420 }
        let pane: CGFloat = MorphMacColumnMetrics.isInspectorSidePaneOpen(for: state)
            ? MorphMacColumnMetrics.effectiveInspectorWidth(for: state, windowWidth: w)
            : 0
        return max(220, min(420, w - MorphRootView.mainMinWidth - pane))
    }

    private var sidebarBar: some View {
        HStack(spacing: 6) {
            if !isWindowFullScreen {
                Color.clear.frame(width: MorphRootView.trafficLightsWidth - 8, height: 1)
            }
            HStack(spacing: 7) {
                MorphAssistantMark(width: 18)
                Text("Morph Code")
                    .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
            }
            .padding(.leading, isWindowFullScreen ? 6 : 0)
            .morphWindowTitlebar()
            Spacer(minLength: 2)
        }
        .padding(.horizontal, 8)
        .frame(height: MorphRootView.headerHeight)
        .background {
            Color.clear
                .morphWindowTitlebar()
        }
    }

    var body: some View {
        if state.isSidebarVisible {
            VStack(spacing: 0) {
                sidebarBar
                MorphCodeSidebarView(state: state)
            }
            .frame(width: sidebarWidth)
            .frame(width: widthState.sidebarPreview, alignment: .leading)
            .clipped()
            .background(MorphSidebarBackdrop())
            .overlay(alignment: .trailing) {
                Rectangle().fill(AnymorphColor.sidebarDivider).frame(width: 1)
            }
            .overlay(alignment: .trailing) {
                MorphPaneResizeHandle(
                    width: $state.codeSidebarWidth,
                    preview: $widthState.sidebarPreview,
                    range: 220...sidebarDragLimit,
                    defaultWidth: MorphRootView.codeSidebarDefaultWidth,
                    growsTowardTrailing: true,
                    accessibilityName: L("Sidebar width")
                )
                .offset(x: MorphPaneResizeHandle.hitWidth / 2)
            }
            .zIndex(2)
        }
    }
}

private struct MorphMacMainColumnScope: View {
    @Bindable var state: MorphAppState
    let widthState: MorphMacWindowWidthState
    let isWindowFullScreen: Bool
    @Binding var isBridgeBannerDismissed: Bool

    private var showsBridgeOutdatedBanner: Bool {
        state.isLocalBridgeOutdated && !isBridgeBannerDismissed
    }

    var body: some View {
        ZStack(alignment: .top) {
            MorphCodeMainArea(state: state, topInset: MorphRootView.headerHeight)
                .padding(.top, showsBridgeOutdatedBanner ? MorphRootView.bridgeOutdatedBannerHeight : 0)
                .frame(width: widthState.heldMainWidth(for: state))
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .clipped()

            MorphMacHeaderFadeOverlay(
                headerHeight: MorphRootView.headerHeight,
                opaqueBackdrop: showsBridgeOutdatedBanner
            )

            VStack(spacing: 0) {
                MorphMacMainHeaderScope(
                    state: state,
                    isWindowFullScreen: isWindowFullScreen
                )
                if showsBridgeOutdatedBanner {
                    MorphMacBridgeOutdatedBanner(
                        state: state,
                        isDismissed: $isBridgeBannerDismissed
                    )
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
        }
        .frame(minWidth: MorphRootView.mainMinWidth, maxWidth: .infinity, maxHeight: .infinity)
        .background(AnymorphColor.bgBase)
        .overlay {
            MorphMacFullViewInspectorOverlay(
                state: state,
                isWindowFullScreen: isWindowFullScreen
            )
        }
        .animation(AnymorphMotion.base, value: isBridgeBannerDismissed)
    }
}

private struct MorphMacFullViewInspectorOverlay: View {
    @Bindable var state: MorphAppState
    let isWindowFullScreen: Bool

    private var sidebarToggleLeading: CGFloat {
        state.isSidebarVisible || isWindowFullScreen ? 8 : MorphRootView.trafficLightsWidth + 10
    }

    var body: some View {
        // Full view (⇧⌘F): the tabs cover the conversation, which stays as it is underneath;
        // ⌥⌘B switches between them.
        ZStack {
            if state.isCodeInspectorFullView {
                MorphCodeInspectorView(
                    state: state,
                    titlebarLeadingInset: sidebarToggleLeading + MorphRootView.sidebarToggleSize
                )
                .background(AnymorphColor.bgBase)
                .overlay(alignment: .topLeading) {
                    MorphMacSidebarToggleButton(state: state)
                        .padding(.leading, sidebarToggleLeading)
                        .frame(height: MorphRootView.headerHeight)
                }
                .transition(.opacity)
                .onAppear {
                    MorphQuoteButton.shared.hide(for: nil)
                    MorphMacCursorOcclusion.reconcileKeyWindowCursor(overlayAppeared: true)
                }
                .onDisappear {
                    MorphMacCursorOcclusion.reconcileKeyWindowCursor(overlayAppeared: false)
                }
            }
        }
        .animation(AnymorphMotion.fast, value: state.isCodeInspectorFullView)
    }
}

private struct MorphMacCodeInspectorColumnScope: View {
    @Bindable var state: MorphAppState
    @Bindable var widthState: MorphMacWindowWidthState

    private var inspectorDragLimit: CGFloat {
        MorphMacWindowLayout.inspectorWidthLimit(
            windowWidth: widthState.width,
            isSidebarVisible: state.isSidebarVisible,
            sidebarWidth: MorphMacColumnMetrics.effectiveSidebarWidth(for: state, windowWidth: widthState.width)
        )
    }

    var body: some View {
        if MorphMacColumnMetrics.isInspectorSidePaneOpen(for: state) {
            let paneWidth = MorphMacColumnMetrics.effectiveInspectorWidth(for: state, windowWidth: widthState.width)
            MorphCodeInspectorView(state: state)
                .frame(width: paneWidth)
                .frame(width: widthState.detailPreview, alignment: .leading)
                .clipped()
                .background(AnymorphColor.bgBase)
                .overlay(alignment: .leading) {
                    Rectangle().fill(AnymorphColor.strokeLight).frame(width: 1)
                }
                .overlay(alignment: .leading) {
                    MorphPaneResizeHandle(
                        width: $state.codeInspectorWidth,
                        preview: $widthState.detailPreview,
                        range: MorphMacWindowLayout.minInspectorWidth...inspectorDragLimit,
                        defaultWidth: MorphRootView.codeInspectorDefaultWidth,
                        growsTowardTrailing: false,
                        accessibilityName: L("Inspector width")
                    )
                    .offset(x: -MorphPaneResizeHandle.hitWidth / 2)
                }
                .zIndex(1)
        }
    }
}

private struct MorphMacSidebarToggleButton: View {
    @Bindable var state: MorphAppState

    var body: some View {
        Button {
            state.isSidebarVisible.toggle()
        } label: {
            Image(systemName: "sidebar.left")
        }
        .morphRound(diameter: MorphRootView.sidebarToggleSize)
        .help(state.isSidebarVisible ? L("Hide Sidebar (⌘B)") : L("Show Sidebar (⌘B)"))
        .accessibilityLabel(state.isSidebarVisible ? L("Hide Sidebar__v2") : L("Show Sidebar"))
    }
}

private struct MorphMacMainHeaderScope: View {
    @Bindable var state: MorphAppState
    let isWindowFullScreen: Bool

    private var sidebarToggleLeading: CGFloat {
        state.isSidebarVisible || isWindowFullScreen ? 8 : MorphRootView.trafficLightsWidth + 10
    }

    var body: some View {
        HStack(spacing: 6) {
            MorphMacSidebarToggleButton(state: state)
            MorphCodeHeaderIdentityScope(state: state)
            Spacer(minLength: 8)
            MorphMacCodeHeaderControlsScope(state: state)
            MorphDetailsToggleScope(state: state)
        }
        .padding(.leading, sidebarToggleLeading)
        .padding(.trailing, 10)
        .frame(height: MorphRootView.headerHeight)
        .background {
            Color.clear
                .morphWindowTitlebar()
        }
    }
}

private struct MorphMacCodeHeaderControlsScope: View {
    @Bindable var state: MorphAppState

    var body: some View {
        MorphCodeInlineSyncIndicator(state: state)
        MorphCodeHeaderContextRingScope(state: state)
        MorphCodeOverviewToggleScope(state: state)
    }
}

/// A slim monochrome strip over Morph Code's main area while this Mac's morphcode daemon is older than the app
/// supports. It points at the Harness settings, where the daemon's version shows, and closes for the session.
private struct MorphMacBridgeOutdatedBanner: View {
    @Bindable var state: MorphAppState
    @Binding var isDismissed: Bool

    var body: some View {
        let current = state.localBridgeHealth?.version ?? state.localCodeDaemonVersion ?? "?"
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(AnymorphColor.fgSecondary)
            Text(L("Local morphcode bridge is outdated (current v%1$@ / recommended v%2$@+)", current, MorphAppState.minimumSupportedDaemonVersion))
                .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary, tabular: true)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Button(L("Open Harness Settings")) {
                state.openSettings(.harness)
            }
            .morphPill(.secondary, height: 24)
            Button {
                isDismissed = true
            } label: {
                Image(systemName: "xmark")
            }
            .morphRound(diameter: 24)
            .help(L("Close"))
            .accessibilityLabel(L("Dismiss bridge version notice"))
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: MorphRootView.bridgeOutdatedBannerHeight)
        .background(AnymorphColor.bgGrouped)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AnymorphColor.strokeLight).frame(height: 1)
        }
    }
}

/// Leave the hairline thin at rest, but accept grabs on either side of it.
private struct MorphPaneResizeHandle: View {
    static let hitWidth: CGFloat = 14

    @Binding var width: CGFloat
    @Binding var preview: CGFloat?
    let range: ClosedRange<CGFloat>
    let defaultWidth: CGFloat
    /// The sidebar grows as the divider moves right; the inspector on the right grows as it moves left.
    let growsTowardTrailing: Bool
    let accessibilityName: String

    @State private var isHovering = false
    @State private var isDragging = false

    private var visibleWidth: CGFloat { clamp(width) }

    var body: some View {
        PaneDividerInput(handle: self)
            .frame(width: Self.hitWidth)
            .frame(maxHeight: .infinity)
            .overlay {
                Rectangle()
                    .fill(isDragging ? AnymorphColor.fgSecondary : AnymorphColor.fgQuaternary)
                    .frame(width: isDragging ? 3 : 2)
                    .overlay { Capsule().fill(AnymorphColor.fgSecondary).frame(width: 4, height: 32) }
                    .opacity(isHovering || isDragging ? 1 : 0)
                    .animation(AnymorphMotion.fast, value: isHovering || isDragging)
                    .allowsHitTesting(false)
            }
            .accessibilityElement()
            .accessibilityLabel(accessibilityName)
            .accessibilityValue(L("%@ points", Int(visibleWidth)))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: width = clamp(visibleWidth + 20)
                case .decrement: width = clamp(visibleWidth - 20)
                @unknown default: break
                }
            }
            .help(L("Drag to resize · Double-click to reset width"))
            .onDisappear { preview = nil }
    }

    private func clamp(_ value: CGFloat) -> CGFloat {
        min(range.upperBound, max(range.lowerBound, value))
    }

    // A native hit target above the hosted inspector keeps WKWebView and text selection
    // from claiming the cursor or the drag as the divider moves under the pointer.
    private struct PaneDividerInput: NSViewRepresentable {
        let handle: MorphPaneResizeHandle

        func makeNSView(context: Context) -> DividerView { DividerView(handle: handle) }
        func updateNSView(_ view: DividerView, context: Context) { view.handle = handle }

        final class DividerView: NSView {
            var handle: MorphPaneResizeHandle
            private var origin: (x: CGFloat, width: CGFloat)?
            private var settle: Task<Void, Never>?

            init(handle: MorphPaneResizeHandle) {
                self.handle = handle
                super.init(frame: .zero)
                addTrackingArea(NSTrackingArea(
                    rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited, .cursorUpdate],
                    owner: self, userInfo: nil
                ))
            }

            required init?(coder: NSCoder) { nil }
            override var mouseDownCanMoveWindow: Bool { false }
            override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
            override func cursorUpdate(with event: NSEvent) { NSCursor.resizeLeftRight.set() }
            override func mouseEntered(with event: NSEvent) { handle.isHovering = true }
            override func mouseExited(with event: NSEvent) { handle.isHovering = false }

            override func mouseDown(with event: NSEvent) {
                if event.clickCount == 2 {
                    withAnimation(AnymorphMotion.base) { handle.width = handle.clamp(handle.defaultWidth) }
                    return
                }
                origin = (event.locationInWindow.x, handle.visibleWidth)
                handle.isDragging = true
            }

            override func mouseDragged(with event: NSEvent) {
                guard let origin else { return }
                NSCursor.resizeLeftRight.set()
                let next = targetWidth(at: event.locationInWindow.x, from: origin)
                guard next != (handle.preview ?? handle.visibleWidth) else { return }
                handle.preview = next
                // Rewrap at a pause, even if the user is still holding the mouse down.
                settle?.cancel()
                settle = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    guard !Task.isCancelled, let self, self.window != nil, let preview = self.handle.preview else { return }
                    self.commit(preview)
                }
            }

            private func targetWidth(at x: CGFloat, from origin: (x: CGFloat, width: CGFloat)) -> CGFloat {
                let dx = x - origin.x
                return handle.clamp((origin.width + (handle.growsTowardTrailing ? dx : -dx)).rounded())
            }

            private func commit(_ next: CGFloat) {
                if handle.width != next { handle.width = next }
                handle.preview = nil
            }

            override func mouseUp(with event: NSEvent) {
                settle?.cancel()
                if let origin {
                    let final = targetWidth(at: event.locationInWindow.x, from: origin)
                    if handle.preview != nil || final != handle.visibleWidth { commit(final) }
                }
                origin = nil
                handle.isDragging = false
                handle.isHovering = bounds.contains(convert(event.locationInWindow, from: nil))
            }
        }
    }
}

/// Isolates `selectedCodeThread` and `codeHeader` observation to the titlebar identity strip so thread switches
/// do not invalidate the outer `MorphRootView` layout shell.
private struct MorphCodeHeaderIdentityScope: View {
    @Bindable var state: MorphAppState

    var body: some View {
        let header = state.codeHeader
        if state.codeDestination == .threads, state.codeNewThreadDraft == nil, let thread = state.selectedCodeThread {
            HStack(spacing: 6) {
                MorphCodeThreadActionsMenu(
                    state: state,
                    thread: thread,
                    title: header.title,
                    contextHelp: header.context
                )
                if let pr = thread.primaryLinkedPR {
                    CodeLinkedPRBadge(pr: pr)
                        .fixedSize()
                }
            }
        } else {
            MorphThreadHeaderTitle(title: header.title, threadId: header.threadId)
                .padding(.horizontal, 10)
                .help(header.context)
                .morphWindowTitlebar()
        }
    }
}

/// Isolates `selectedCodeThread` observation for the header context ring so thread switches stay scoped to the ring.
private struct MorphCodeHeaderContextRingScope: View {
    @Bindable var state: MorphAppState

    var body: some View {
        if state.codeDestination == .threads, let thread = state.selectedCodeThread {
            MorphCodeHeaderContextRing(state: state, thread: thread)
        }
    }
}

/// Isolates Overview panel toggle button observation from `MorphRootView.body`.
private struct MorphCodeOverviewToggleScope: View {
    @Bindable var state: MorphAppState

    var body: some View {
        if state.codeDestination == .threads,
           let threadId = state.selectedCodeThreadId {
            let box = state.codeThreadBox(for: threadId)
            if let thread = box.thread, !thread.isSideChat {
                let isShown = state.isCodeOverviewShown
                let count = (!isShown && box.hasOverviewContent) ? state.codeOverviewSideChatItems(of: thread.id).count : 0
                Button {
                    state.toggleCodeOverview()
                } label: {
                    Image(systemName: "list.bullet.rectangle.portrait")
                        .font(.system(size: 12.5, weight: isShown ? .medium : .regular))
                }
                .morphRound(diameter: 28, isActive: isShown)
                .overlay(alignment: .topTrailing) {
                    if !isShown, count > 0 {
                        MorphCountBadge(count)
                            .offset(x: 4, y: -1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .help(isShown ? L("Hide Overview (⌥⌘O)") : L("Show Overview (⌥⌘O)"))
                .accessibilityLabel(L("Overview"))
            }
        }
    }
}

/// Isolates Code inspector toggle and pending approval badge observation from `MorphRootView.body`.
private struct MorphDetailsToggleScope: View {
    @Bindable var state: MorphAppState

    var body: some View {
        let isRightPanePresented = state.isCodeInspectorPresented
        let pending = state.pendingCodeApprovalCount
        Button {
            state.toggleCodeInspector()
        } label: {
            Image(systemName: "sidebar.right")
        }
        .morphRound(diameter: 28)
        .overlay(alignment: .topTrailing) {
            if !isRightPanePresented, pending > 0 {
                MorphCountBadge(pending)
                    .offset(x: 4, y: -1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .help(isRightPanePresented ? L("Close Panel (⌘J)") : L("Open Panel (⌘J)"))
        .accessibilityLabel(pending == 0 ? L("Detail Panel") : L("Detail Panel, %@ awaiting approval", pending))
    }
}

/// Keeps visited layers mounted in a `ZStack` while pausing animations and parking offscreen layers at `-100_000`
/// so switching code views swaps immediately without tearing down `WKWebView`, terminal, or `NSTextView` trees.
struct MorphKeepAliveStack<Key: Hashable & Sendable, Content: View>: View {
    let active: Key
    let items: [Key]
    @ViewBuilder let content: (Key) -> Content
    @Environment(\.morphTabPaneVisibility) private var parentPaneVisibility
    @State private var deck: MorphKeepAliveDeck<Key>
    @State private var visibilityStore = MorphTabPaneVisibilityStore<Key>()

    init(
        active: Key,
        items: [Key],
        @ViewBuilder content: @escaping (Key) -> Content
    ) {
        self.active = active
        self.items = items
        self.content = content
        self._deck = State(initialValue: MorphKeepAliveDeck(initialKey: active))
    }

    var body: some View {
        ZStack {
            ForEach(items, id: \.self) { item in
                if deck.isMounted(item, active: active) {
                    let isItemActive = deck.isActive(item, active: active)
                    let itemVisibility = visibilityStore.token(
                        for: item,
                        isActive: isItemActive,
                        parent: parentPaneVisibility
                    )
                    content(item)
                        .environment(\.morphTabPaneVisibility, itemVisibility)
                        .opacity(isItemActive ? 1 : 0)
                        .allowsHitTesting(isItemActive)
                        .accessibilityHidden(!isItemActive)
                        .offset(x: isItemActive ? 0 : -100_000)
                        .zIndex(isItemActive ? 1 : 0)
                }
            }
        }
        .clipped()
        .animation(nil, value: active)
        .onChange(of: active, initial: true) { _, newValue in
            deck.recordVisit(newValue)
            visibilityStore.syncActive(newValue, parent: parentPaneVisibility)
        }
    }
}

/// Zero-size sibling hosting app-lifetime sync, appearance, notification, and foreground observers
/// so thread switches and navigation never invalidate `MorphRootView.body`.
private struct MorphRootSideEffectsScope: View {
    let state: MorphAppState

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onAppear {
                state.themeMode.applyToApplication()
                state.startRealtimeSync()
                MorphNotificationManager.shared.configure(state: state)
                MorphNotificationManager.shared.requestAuthorizationIfNeeded()
            }
            .onChange(of: state.themeMode) { _, mode in
                mode.applyToApplication()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                // Coming back to the window counts as seeing the open thread's finished turn.
                if let threadId = state.selectedCodeThreadId {
                    state.markCodeThreadReadIfViewing(threadId)
                }
            }
    }
}

/// Zero-size sibling publishing `.focusedSceneValue(\.morphCodeThreadContext, ...)` from `codeThreadBox(for:)`
/// so switching threads never invalidates `MorphRootView.body`.
private struct MorphRootFocusedThreadScope: View {
    let state: MorphAppState

    var body: some View {
        let activeThread: CodeThread? = state.selectedCodeThreadId.flatMap { state.codeThreadBox(for: $0).thread }
        let renameAction: (@MainActor () -> Void)? = activeThread.map { thread in
            { @MainActor in state.codeThreadPendingRename = thread }
        }
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .focusedSceneValue(
                \.morphCodeThreadContext,
                MorphFocusedCodeThreadContext(
                    thread: activeThread,
                    isCodeModeActive: true,
                    isSecondaryWindow: false,
                    rename: renameAction
                )
            )
    }
}
