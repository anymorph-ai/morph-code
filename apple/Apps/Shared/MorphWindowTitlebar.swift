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
    private static var clampedWindowNumbers: Set<Int> = []
    /// Optional hook set by the macOS app target to defer clamping while initial multi-display launch
    /// restoration is settling.
    public static var isDeferringClamp: ((NSWindow) -> Bool)?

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

    /// Clamps an oversized initial window frame to its own screen's visible bounds so default sizes
    /// (e.g. 1180x780) never open clipped off the trailing edge of narrower displays (such as 1024x768),
    /// without ever pulling a window onto a different monitor via `NSScreen.main`.
    public static func clampToVisibleScreenIfNeeded(_ window: NSWindow) {
        guard window.isVisible,
              window.windowNumber > 0,
              !window.styleMask.contains(.fullScreen),
              window.styleMask.contains(.resizable),
              !window.inLiveResize,
              isDeferringClamp?(window) != true,
              !clampedWindowNumbers.contains(window.windowNumber) else {
            return
        }

        let currentFrame = MacWindowRect(
            x: Double(window.frame.origin.x),
            y: Double(window.frame.origin.y),
            width: Double(window.frame.size.width),
            height: Double(window.frame.size.height)
        )
        let screenDescriptors = NSScreen.screens.map { screen in
            MacDisplayDescriptor(
                uuid: nil,
                displayID: nil,
                frame: MacWindowRect(
                    x: Double(screen.frame.origin.x),
                    y: Double(screen.frame.origin.y),
                    width: Double(screen.frame.size.width),
                    height: Double(screen.frame.size.height)
                ),
                visibleFrame: MacWindowRect(
                    x: Double(screen.visibleFrame.origin.x),
                    y: Double(screen.visibleFrame.origin.y),
                    width: Double(screen.visibleFrame.size.width),
                    height: Double(screen.visibleFrame.size.height)
                )
            )
        }
        let targetVisible: MacWindowRect?
        if let screen = window.screen {
            targetVisible = MacWindowRect(
                x: Double(screen.visibleFrame.origin.x),
                y: Double(screen.visibleFrame.origin.y),
                width: Double(screen.visibleFrame.size.width),
                height: Double(screen.visibleFrame.size.height)
            )
        } else if let best = MacWindowPlacementPolicy.bestScreen(for: currentFrame, in: screenDescriptors) {
            targetVisible = best.visibleFrame
        } else if let fallback = NSScreen.main ?? NSScreen.screens.first {
            targetVisible = MacWindowRect(
                x: Double(fallback.visibleFrame.origin.x),
                y: Double(fallback.visibleFrame.origin.y),
                width: Double(fallback.visibleFrame.size.width),
                height: Double(fallback.visibleFrame.size.height)
            )
        } else {
            targetVisible = nil
        }

        guard let targetVisible,
              let clamped = MacWindowPlacementPolicy.clampedFrameIfNeeded(
                  frame: currentFrame,
                  minWidth: Double(window.minSize.width),
                  minHeight: Double(window.minSize.height),
                  visibleFrame: targetVisible
              ) else {
            return
        }
        clampedWindowNumbers.insert(window.windowNumber)
        window.setFrame(
            NSRect(x: clamped.x, y: clamped.y, width: clamped.width, height: clamped.height),
            display: true
        )
    }

    /// Installs (once per window) and applies custom traffic-light positioning so the close/minimize/zoom
    /// buttons sit concentrically inside the top-left corner and align vertically with Morph's custom header bar.
    public static func configureTrafficLights(
        for window: NSWindow,
        headerHeight: CGFloat = CGFloat(MacTrafficLightLayout.defaultHeaderHeight)
    ) {
        guard window.styleMask.contains(.titled),
              window.styleMask.contains(.fullSizeContentView),
              window.titlebarAppearsTransparent,
              window.sheetParent == nil,
              !(window is NSPanel),
              let closeButton = window.standardWindowButton(.closeButton),
              let titlebarView = closeButton.superview else {
            return
        }

        if let existing = titlebarView.subviews.first(where: { $0 is MorphTrafficLightLayoutHookView })
            as? MorphTrafficLightLayoutHookView {
            existing.headerHeight = headerHeight
            existing.applyIfNeeded()
            return
        }

        let hook = MorphTrafficLightLayoutHookView(frame: titlebarView.bounds, headerHeight: headerHeight)
        hook.autoresizingMask = [.width, .height]
        titlebarView.addSubview(hook, positioned: .below, relativeTo: nil)
        hook.installObservers(for: window)
        hook.applyIfNeeded(forceRefreshTrackingAreas: true)
    }

    fileprivate static func hasInstalledTrafficLightHook(for window: NSWindow) -> Bool {
        guard let closeButton = window.standardWindowButton(.closeButton),
              let titlebarView = closeButton.superview else {
            return false
        }
        return titlebarView.subviews.contains(where: { $0 is MorphTrafficLightLayoutHookView })
    }
}

/// Zero-hit-test subview attached to AppKit's `NSTitlebarView` so traffic-light button origins stay aligned
/// with Morph's custom header bar across initial display, live resize, fullscreen exit, and backing-scale changes.
@MainActor
private final class MorphTrafficLightLayoutHookView: NSView {
    private static let updateMouseTrackingSelector = NSSelectorFromString("_updateMouseTracking")
    private static let orderedButtonTypes: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]

    var headerHeight: CGFloat
    private weak var observedWindow: NSWindow?
    private var nativeButtonOffsetsX: [NSWindow.ButtonType: CGFloat] = [:]
    private var isApplying = false
    private var isRefreshingTrackingAreas = false
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init(frame frameRect: NSRect, headerHeight: CGFloat) {
        self.headerHeight = headerHeight
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            installObservers(for: window)
            applyIfNeeded(forceRefreshTrackingAreas: true)
        }
    }

    override func layout() {
        super.layout()
        applyIfNeeded()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        let inLiveResize = (window ?? observedWindow)?.inLiveResize == true
        applyIfNeeded(forceRefreshTrackingAreas: !inLiveResize)
    }

    func installObservers(for window: NSWindow) {
        guard observedWindow !== window else { return }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        observedWindow = window

        let specs: [(name: Notification.Name, forceRefresh: Bool, clampOnKey: Bool)] = [
            (NSWindow.didResizeNotification, false, false),
            (NSWindow.didEndLiveResizeNotification, true, false),
            (NSWindow.didExitFullScreenNotification, true, false),
            (NSWindow.didDeminiaturizeNotification, true, false),
            (NSWindow.didBecomeKeyNotification, false, true),
            (NSWindow.didResignKeyNotification, false, false),
            (NSWindow.didChangeBackingPropertiesNotification, true, false),
        ]
        for (name, forceRefresh, clampOnKey) in specs {
            let observer = NotificationCenter.default.addObserver(
                forName: name,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.applyIfNeeded(forceRefreshTrackingAreas: forceRefresh)
                    if clampOnKey, let targetWindow = self.window ?? self.observedWindow {
                        MorphWindowTitlebar.clampToVisibleScreenIfNeeded(targetWindow)
                    }
                }
            }
            observers.append(observer)
        }
    }

    func applyIfNeeded(forceRefreshTrackingAreas: Bool = false) {
        guard !isApplying,
              let window = self.window ?? observedWindow,
              let titlebarView = self.superview,
              titlebarView.userInterfaceLayoutDirection == .leftToRight,
              !window.styleMask.contains(.fullScreen) else {
            return
        }

        let buttons: [(NSWindow.ButtonType, NSButton)] = Self.orderedButtonTypes.compactMap { type in
            guard let button = window.standardWindowButton(type),
                  button.superview === titlebarView else {
                return nil
            }
            return (type, button)
        }
        guard let first = buttons.first else { return }

        if nativeButtonOffsetsX.isEmpty {
            let hasDistinctPositions = buttons.count <= 1
                || buttons.dropFirst().contains { $0.1.frame.origin.x > first.1.frame.origin.x }
            if hasDistinctPositions {
                let baseX = first.1.frame.origin.x
                for (type, button) in buttons {
                    nativeButtonOffsetsX[type] = max(0, button.frame.origin.x - baseX)
                }
            }
        }

        let metrics: [MacTrafficLightLayout.ButtonMetric] = buttons.map { type, button in
            let offsetX = nativeButtonOffsetsX[type] ?? max(0, button.frame.origin.x - first.1.frame.origin.x)
            return MacTrafficLightLayout.ButtonMetric(
                nativeOriginX: Double(offsetX),
                width: Double(button.frame.width),
                height: Double(button.frame.height)
            )
        }

        guard let resolved = MacTrafficLightLayout.resolve(
            headerHeight: Double(headerHeight),
            titlebarHeight: Double(titlebarView.bounds.height),
            titlebarIsFlipped: titlebarView.isFlipped,
            buttons: metrics,
            isFullScreen: window.styleMask.contains(.fullScreen)
        ) else {
            return
        }

        isApplying = true
        var moved = false
        for ((_, button), target) in zip(buttons, resolved.origins) {
            let targetOrigin = NSPoint(x: target.x, y: target.y)
            if abs(button.frame.origin.x - targetOrigin.x) > 0.25
                || abs(button.frame.origin.y - targetOrigin.y) > 0.25 {
                button.setFrameOrigin(targetOrigin)
                moved = true
            }
        }
        isApplying = false

        if moved || forceRefreshTrackingAreas {
            refreshTrackingAreas(titlebarView: titlebarView, window: window)
        }
    }

    private func refreshTrackingAreas(titlebarView: NSView, window: NSWindow) {
        guard !isRefreshingTrackingAreas else { return }
        isRefreshingTrackingAreas = true
        defer { isRefreshingTrackingAreas = false }

        titlebarView.updateTrackingAreas()
        if let themeFrame = window.contentView?.superview,
           themeFrame.responds(to: Self.updateMouseTrackingSelector) {
            _ = themeFrame.perform(Self.updateMouseTrackingSelector)
        }
    }
}

@MainActor
final class MorphWeakWindowBox {
    weak var window: NSWindow?
}

/// Captures the hosting `NSWindow` without intercepting hit-testing.
struct MorphWindowReader: NSViewRepresentable {
    let box: MorphWeakWindowBox

    final class ReaderNSView: NSView {
        var box: MorphWeakWindowBox?
        weak var boundWindow: NSWindow?
        nonisolated(unsafe) private var keyObserver: NSObjectProtocol?

        deinit {
            if let keyObserver {
                NotificationCenter.default.removeObserver(keyObserver)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            bindWindowIfNeeded(window)
        }

        func bindWindowIfNeeded(_ targetWindow: NSWindow?) {
            if box?.window !== targetWindow {
                box?.window = targetWindow
            }
            guard boundWindow !== targetWindow else { return }
            boundWindow = targetWindow
            if let keyObserver {
                NotificationCenter.default.removeObserver(keyObserver)
                self.keyObserver = nil
            }
            guard let targetWindow else { return }

            let alreadyManaged = MorphWindowTitlebar.hasInstalledTrafficLightHook(for: targetWindow)
            if !alreadyManaged {
                MorphWindowTitlebar.configureTrafficLights(for: targetWindow)
                MorphWindowTitlebar.clampToVisibleScreenIfNeeded(targetWindow)
                DispatchQueue.main.async { [weak targetWindow] in
                    guard let targetWindow else { return }
                    MorphWindowTitlebar.configureTrafficLights(for: targetWindow)
                    MorphWindowTitlebar.clampToVisibleScreenIfNeeded(targetWindow)
                }
            }

            if !MorphWindowTitlebar.hasInstalledTrafficLightHook(for: targetWindow) {
                keyObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didBecomeKeyNotification,
                    object: targetWindow,
                    queue: .main
                ) { [weak self, weak targetWindow] _ in
                    Task { @MainActor [weak self, weak targetWindow] in
                        guard let targetWindow else { return }
                        MorphWindowTitlebar.configureTrafficLights(for: targetWindow)
                        MorphWindowTitlebar.clampToVisibleScreenIfNeeded(targetWindow)
                        if MorphWindowTitlebar.hasInstalledTrafficLightHook(for: targetWindow),
                           let self,
                           let observer = self.keyObserver {
                            NotificationCenter.default.removeObserver(observer)
                            self.keyObserver = nil
                        }
                    }
                }
            }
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
        guard let window = nsView.window else { return }
        if box.window !== window {
            box.window = window
        }
        if nsView.boundWindow !== window {
            nsView.bindWindowIfNeeded(window)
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
