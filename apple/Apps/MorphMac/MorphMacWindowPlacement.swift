import AppKit
import CoreGraphics
import MorphCore
import SwiftUI

/// Preserves and restores MorphMac's main window frame and physical display across app updates and relaunches.
///
/// SwiftUI's `Window("Morph", id: "main")` relies on AppKit's `NSWindow Frame main` autosave, which re-projects
/// saved offsets onto whichever monitor is currently `NSScreen.main` on launch rather than pinning the window
/// back to its original display. During an update restart (1-15s gap across download, quit, bundle swap, and
/// relaunch), macOS often shifts active focus to another display, moving Morph from Display 1 to Display 2.
@MainActor
final class MorphMacWindowPlacement {
    static let shared = MorphMacWindowPlacement()

    private static let recordDebounceDelay: Duration = .milliseconds(250)
    private static var displayUUIDCache: [CGDirectDisplayID: String] = [:]
    private static var screenParametersObserver: NSObjectProtocol?

    private weak var observedWindow: NSWindow?
    private var windowObservers: [NSObjectProtocol] = []
    private var preparedForLaunch = false
    private var lastSavedSnapshot: MacWindowPlacementSnapshot?
    private var pendingLaunchSnapshot: MacWindowPlacementSnapshot?
    private var isLaunchRestoreActive = false
    private var isApplyingRestoreFrame = false
    private var settlementTask: Task<Void, Never>?
    private var maxTimeoutTask: Task<Void, Never>?
    private var recordDebounceTask: Task<Void, Never>?

    private init() {}

    /// Loads the persisted placement snapshot before SwiftUI creates or moves any window on launch.
    func prepareForLaunch() {
        guard !preparedForLaunch else { return }
        preparedForLaunch = true

        let loaded = MacWindowPlacementPolicy.loadSnapshot(from: .standard)
        lastSavedSnapshot = loaded
        if let loaded {
            pendingLaunchSnapshot = loaded
            isLaunchRestoreActive = true
        }
    }

    /// Returns `true` while initial launch display restoration is still settling for `window`.
    func isRestoringLaunchPlacement(for window: NSWindow) -> Bool {
        guard isLaunchRestoreActive else { return false }
        return observedWindow === window || Self.isMainWindow(window)
    }

    /// Returns `true` when `window` is already bound as the observed main window.
    func isObservingMainWindow(_ window: NSWindow) -> Bool {
        observedWindow === window
    }

    /// Attaches lifecycle observers to the main `NSWindow` and enforces pending launch restoration.
    func attachMainWindow(_ window: NSWindow) {
        prepareForLaunch()

        if observedWindow !== window {
            removeWindowObservers()
            observedWindow = window
            installWindowObservers(on: window)
            if isLaunchRestoreActive {
                scheduleMaxLaunchTimeout(for: window)
            }
        }

        if isLaunchRestoreActive {
            applyPendingRestoreIfNeeded(on: window)
            Task { @MainActor [weak self] in
                guard let self, let window = self.observedWindow else { return }
                self.applyPendingRestoreIfNeeded(on: window)
            }
        } else if window.isVisible, !window.inLiveResize {
            recordPlacement(of: window, synchronize: false)
        }
    }

    /// Captures the main window's current frame and display immediately (called right before update/quit).
    func snapshotNow(synchronize: Bool = false) {
        recordDebounceTask?.cancel()
        recordDebounceTask = nil
        if isLaunchRestoreActive {
            if synchronize {
                UserDefaults.standard.synchronize()
            }
            return
        }
        if let window = observedWindow ?? Self.findMainWindow() {
            recordPlacement(of: window, synchronize: synchronize)
        } else if synchronize {
            UserDefaults.standard.synchronize()
        }
    }

    // MARK: - Window Observation

    private func installWindowObservers(on window: NSWindow) {
        let center = NotificationCenter.default
        let debouncedPositionNames: [Notification.Name] = [
            NSWindow.didMoveNotification,
            NSWindow.didResizeNotification,
        ]
        for name in debouncedPositionNames {
            windowObservers.append(
                center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, let window = self.observedWindow else { return }
                        self.handleWindowGeometryChanged(window, immediate: false)
                    }
                }
            )
        }

        let immediatePositionNames: [Notification.Name] = [
            NSWindow.didEndLiveResizeNotification,
            NSWindow.didChangeScreenNotification,
            NSWindow.didExitFullScreenNotification,
        ]
        for name in immediatePositionNames {
            windowObservers.append(
                center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, let window = self.observedWindow else { return }
                        self.handleWindowGeometryChanged(window, immediate: true)
                    }
                }
            )
        }

        let activationNames: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
        ]
        for name in activationNames {
            windowObservers.append(
                center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, let window = self.observedWindow else { return }
                        if self.isLaunchRestoreActive {
                            self.applyPendingRestoreIfNeeded(on: window)
                        }
                    }
                }
            )
        }

        let userInteractionNames: [Notification.Name] = [
            NSWindow.willStartLiveResizeNotification,
            NSWindow.willEnterFullScreenNotification,
        ]
        for name in userInteractionNames {
            windowObservers.append(
                center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, let window = self.observedWindow else { return }
                        self.recordDebounceTask?.cancel()
                        self.recordDebounceTask = nil
                        if self.isLaunchRestoreActive {
                            self.finishLaunchRestore(for: window, recordCurrent: false)
                        }
                    }
                }
            )
        }

        windowObservers.append(
            center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let window = self.observedWindow else { return }
                    self.recordDebounceTask?.cancel()
                    self.recordDebounceTask = nil
                    if !self.isLaunchRestoreActive {
                        self.recordPlacement(of: window, synchronize: false)
                    }
                }
            }
        )
    }

    private func removeWindowObservers() {
        recordDebounceTask?.cancel()
        recordDebounceTask = nil
        let center = NotificationCenter.default
        for observer in windowObservers {
            center.removeObserver(observer)
        }
        windowObservers.removeAll()
    }

    private func handleWindowGeometryChanged(_ window: NSWindow, immediate: Bool) {
        guard !isApplyingRestoreFrame else { return }
        if isLaunchRestoreActive {
            if window.inLiveResize || NSEvent.pressedMouseButtons != 0 {
                finishLaunchRestore(for: window, recordCurrent: !window.inLiveResize && immediate)
                if !window.inLiveResize && !immediate {
                    scheduleDebouncedRecordPlacement(for: window)
                }
            } else {
                applyPendingRestoreIfNeeded(on: window)
            }
            return
        }
        if window.inLiveResize {
            recordDebounceTask?.cancel()
            recordDebounceTask = nil
            return
        }
        if immediate {
            recordDebounceTask?.cancel()
            recordDebounceTask = nil
            recordPlacement(of: window, synchronize: false)
        } else {
            scheduleDebouncedRecordPlacement(for: window)
        }
    }

    private func scheduleDebouncedRecordPlacement(for window: NSWindow) {
        guard !window.inLiveResize else { return }
        recordDebounceTask?.cancel()
        recordDebounceTask = Task { @MainActor [weak self, weak window] in
            try? await Task.sleep(for: Self.recordDebounceDelay)
            guard !Task.isCancelled, let self, let window, !self.isLaunchRestoreActive, !window.inLiveResize else {
                return
            }
            self.recordDebounceTask = nil
            self.recordPlacement(of: window, synchronize: false)
        }
    }

    // MARK: - Launch Restoration

    private func applyPendingRestoreIfNeeded(on window: NSWindow) {
        guard isLaunchRestoreActive, let snapshot = pendingLaunchSnapshot else { return }
        if window.inLiveResize || NSEvent.pressedMouseButtons != 0 || window.styleMask.contains(.fullScreen) {
            finishLaunchRestore(for: window, recordCurrent: true)
            return
        }

        let screens = Self.currentDisplayDescriptors()
        let minWidth = max(300.0, Double(window.minSize.width))
        let minHeight = max(300.0, Double(window.minSize.height))
        guard let target = MacWindowPlacementPolicy.resolveRestoredFrame(
            from: snapshot,
            screens: screens,
            minWidth: minWidth,
            minHeight: minHeight
        ) else {
            // The original display is no longer connected; let macOS keep the window on an active display.
            finishLaunchRestore(for: window, recordCurrent: window.isVisible)
            return
        }

        let current = Self.windowRect(from: window.frame)
        if MacWindowPlacementPolicy.needsFrameAdjustment(current: current, target: target) {
            isApplyingRestoreFrame = true
            window.setFrame(Self.nsRect(from: target), display: window.isVisible)
            if !window.frameAutosaveName.isEmpty {
                window.saveFrame(usingName: window.frameAutosaveName)
            }
            isApplyingRestoreFrame = false
        }

        if window.isVisible {
            scheduleLaunchRestoreSettlement(for: window)
        }
    }

    private func scheduleLaunchRestoreSettlement(for window: NSWindow) {
        guard settlementTask == nil else { return }
        settlementTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self else { return }
            self.settlementTask = nil
            let targetWindow = self.observedWindow
            if let targetWindow, self.isLaunchRestoreActive {
                self.applyPendingRestoreIfNeeded(on: targetWindow)
            }
            self.finishLaunchRestore(for: targetWindow, recordCurrent: true)
        }
    }

    private func scheduleMaxLaunchTimeout(for window: NSWindow) {
        maxTimeoutTask?.cancel()
        maxTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, self.isLaunchRestoreActive else { return }
            self.maxTimeoutTask = nil
            let targetWindow = self.observedWindow
            self.finishLaunchRestore(for: targetWindow, recordCurrent: targetWindow?.isVisible == true)
        }
    }

    private func finishLaunchRestore(for window: NSWindow?, recordCurrent: Bool) {
        settlementTask?.cancel()
        settlementTask = nil
        maxTimeoutTask?.cancel()
        maxTimeoutTask = nil
        isLaunchRestoreActive = false
        pendingLaunchSnapshot = nil

        guard let window else { return }
        if !window.frameAutosaveName.isEmpty, window.isVisible {
            window.saveFrame(usingName: window.frameAutosaveName)
        }
        MorphWindowTitlebar.clampToVisibleScreenIfNeeded(window)
        if recordCurrent, window.isVisible {
            recordPlacement(of: window, synchronize: false)
        }
    }

    // MARK: - Snapshot Recording

    private func recordPlacement(of window: NSWindow, synchronize: Bool) {
        let screens = Self.currentDisplayDescriptors()
        let currentScreen = window.screen.map(Self.displayDescriptor(for:))
        guard let snapshot = MacWindowPlacementPolicy.captureSnapshot(
            frame: Self.windowRect(from: window.frame),
            screen: currentScreen,
            screens: screens,
            isFullScreen: window.styleMask.contains(.fullScreen),
            isMiniaturized: window.isMiniaturized,
            previousSnapshot: lastSavedSnapshot
        ) else {
            return
        }
        lastSavedSnapshot = snapshot
        MacWindowPlacementPolicy.saveSnapshot(snapshot, to: .standard)
        if synchronize {
            UserDefaults.standard.synchronize()
        }
    }

    // MARK: - AppKit Helpers

    static func currentDisplayDescriptors() -> [MacDisplayDescriptor] {
        NSScreen.screens.map(displayDescriptor(for:))
    }

    static func displayDescriptor(for screen: NSScreen) -> MacDisplayDescriptor {
        let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        let uuid = displayID.flatMap(cachedDisplayUUID(for:))
        return MacDisplayDescriptor(
            uuid: uuid,
            displayID: displayID,
            frame: windowRect(from: screen.frame),
            visibleFrame: windowRect(from: screen.visibleFrame)
        )
    }

    private static func cachedDisplayUUID(for displayID: CGDirectDisplayID) -> String? {
        guard displayID != 0 else { return nil }
        if screenParametersObserver == nil {
            screenParametersObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    displayUUIDCache.removeAll(keepingCapacity: true)
                }
            }
        }
        if let cached = displayUUIDCache[displayID] {
            return cached
        }
        guard let cfUUID = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else {
            return nil
        }
        let uuid = CFUUIDCreateString(nil, cfUUID) as String
        displayUUIDCache[displayID] = uuid
        return uuid
    }

    static func windowRect(from rect: NSRect) -> MacWindowRect {
        MacWindowRect(
            x: Double(rect.origin.x),
            y: Double(rect.origin.y),
            width: Double(rect.size.width),
            height: Double(rect.size.height)
        )
    }

    static func nsRect(from rect: MacWindowRect) -> NSRect {
        NSRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }

    private static func findMainWindow() -> NSWindow? {
        NSApp.windows.first(where: isMainWindow(_:))
    }

    private static func isMainWindow(_ window: NSWindow) -> Bool {
        guard window.sheetParent == nil,
              !(window is NSPanel),
              window.canBecomeMain,
              window.identifier?.rawValue.hasPrefix("code-thread") != true else {
            return false
        }
        if let raw = window.identifier?.rawValue {
            if raw == "main" || raw.hasPrefix("main-") || raw.hasPrefix("main.") {
                return true
            }
        }
        return window.title == "Morph" || window.title == "Morph Code"
    }
}

/// Zero-hit-test bridge attached to `MorphMainWindow` to bind the main `NSWindow` to `MorphMacWindowPlacement`.
struct MorphMainWindowPlacementBridge: NSViewRepresentable {
    final class BridgeNSView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                MorphMacWindowPlacement.shared.attachMainWindow(window)
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> BridgeNSView {
        BridgeNSView()
    }

    func updateNSView(_ nsView: BridgeNSView, context: Context) {
        guard let window = nsView.window,
              !MorphMacWindowPlacement.shared.isObservingMainWindow(window) else {
            return
        }
        MorphMacWindowPlacement.shared.attachMainWindow(window)
    }
}
