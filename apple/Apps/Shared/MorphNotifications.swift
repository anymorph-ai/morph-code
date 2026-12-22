import Foundation
@preconcurrency import UserNotifications
import MorphCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Morph Code's desktop and iOS notifications: a finished turn, a failed turn, or an approval, question or browser
/// handoff waiting on the member while they look elsewhere. Notification sounds are delivered through
/// `UNUserNotificationCenter` (`content.sound = .default`) so macOS Focus mode, Notification Center sound toggles,
/// Alert volume, and the system sound-effects output device setting are respected. Clicking a notification opens
/// its thread in Morph Code.
///
/// Runs outside an `.app` bundle (unit tests, `swift run`, an unsigned CLI launch) do nothing at all, since
/// `UNUserNotificationCenter.current()` traps without a bundle identifier.
@MainActor
final class MorphNotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = MorphNotificationManager()

    private weak var state: MorphAppState?
    #if os(macOS)
    private var isConfigured = false
    #endif
    private var hasRegisteredDelegate = false
    private var hasRequestedAuthorization = false
    /// A notification click that arrived before `configure(state:)` attached the app state (for example on a cold launch).
    private var pendingTarget: MorphNotificationTarget?
    private var openTask: Task<Void, Never>?
    #if os(macOS)
    private var mainWindowOpener: (() -> Void)?
    #endif

    /// Whether this process can use the user notification center at all.
    private var canUseNotificationCenter: Bool {
        guard let identifier = Bundle.main.bundleIdentifier, !identifier.isEmpty else { return false }
        guard Bundle.main.bundleURL.pathExtension == "app" else { return false }
        #if os(macOS)
        let env = ProcessInfo.processInfo.environment
        if env["MORPH_ALLOW_DEV_NOTIFICATIONS"] != "1" {
            guard BundleRegistrationPolicy.isEligibleAppBundle(
                bundlePath: Bundle.main.bundleURL.path,
                bundleIdentifier: identifier
            ) else {
                return false
            }
        }
        #endif
        return true
    }

    private override init() {
        super.init()
    }

    /// Registers this manager as `UNUserNotificationCenter.current().delegate` on macOS.
    /// Must be called before `applicationDidFinishLaunching` returns so macOS never drops notification click responses.
    func registerDelegateIfNeeded() {
        guard !hasRegisteredDelegate, canUseNotificationCenter else { return }
        hasRegisteredDelegate = true
        #if os(macOS)
        UNUserNotificationCenter.current().delegate = self
        #endif
    }

    #if os(macOS)
    /// Stores SwiftUI's `openWindow(id: "main")` action so clicking a notification can reopen a closed main window.
    func setMainWindowOpener(_ opener: @escaping () -> Void) {
        mainWindowOpener = opener
    }
    #endif

    #if os(macOS)
    /// Wires the app state's notification events here once. Later calls only refresh the state it reports to.
    /// Guarded to macOS so iOS relies exclusively on APNs via `MorphPushCoordinator` without emitting duplicate local alerts.
    func configure(state: MorphAppState) {
        self.state = state
        state.codeOnNotificationEvent = { [weak self, weak state] event in
            guard let self, let state else { return }
            MainActor.assumeIsolated {
                self.deliver(event, state: state)
            }
        }
        registerDelegateIfNeeded()
        if !isConfigured {
            isConfigured = true
            requestAuthorizationIfNeeded()
        }
        flushPendingTargetIfReady()
    }

    private func flushPendingTargetIfReady() {
        guard state != nil, let target = pendingTarget else { return }
        pendingTarget = nil
        open(target)
    }
    #endif

    private func open(_ target: MorphNotificationTarget) {
        switch target {
        case .codeThread(let threadId):
            openThread(threadId)
        }
    }

    /// Asks once, gently: the system shows its prompt only the first time, and a refusal is kept quietly.
    /// Uses Swift concurrency (`await`) rather than the ObjC completion handler so Swift 6's `@MainActor`
    /// isolation never traps when UserNotifications invokes completion callbacks on its background XPC queue.
    func requestAuthorizationIfNeeded() {
        guard canUseNotificationCenter, !hasRequestedAuthorization else { return }
        hasRequestedAuthorization = true
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        }
    }

    /// Posts the event as a local notification, delegating alert sound playback to `UNUserNotificationCenter`.
    func deliver(_ event: CodeNotificationEvent, state: MorphAppState) {
        guard state.isCodeNotificationEnabled(for: event.kind) else { return }
        guard canUseNotificationCenter else { return }

        let content = UNMutableNotificationContent()
        content.title = MorphNotificationText.cleanInline(event.title, limit: 80)
        if let rawSub = event.subtitle {
            let cleanSub = MorphNotificationText.cleanInline(rawSub, limit: 80)
            if !cleanSub.isEmpty {
                content.subtitle = cleanSub
            }
        }
        let cleanBody = MorphNotificationText.excerpt(event.body, limit: 160)
        content.body = cleanBody.isEmpty ? L("You have a new update.") : cleanBody
        content.userInfo = ["threadId": event.threadId]
        content.threadIdentifier = "code-\(event.threadId)"
        content.sound = MorphLocalNotificationPolicy.usesDefaultSystemSound(
            soundEnabled: state.codeNotificationSoundEnabled
        ) ? .default : nil

        let request = UNNotificationRequest(
            identifier: "morph-code-\(event.kind.rawValue)-\(event.threadId)-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        Task {
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    /// Opens the notification's thread in Morph Code and brings the app's main window forward.
    func openThread(_ threadId: String) {
        guard let state else {
            pendingTarget = .codeThread(threadId)
            return
        }
        state.appMode = .code
        state.codeDestination = .threads
        state.isSettingsPresented = false
        state.isCommandPalettePresented = false
        state.isCodeArchivePresented = false
        #if os(macOS)
        activateMainWindow()
        #endif
        openTask?.cancel()
        if let thread = state.codeThreads.first(where: { $0.id == threadId }) {
            #if os(macOS)
            if thread.isSideChat {
                // A side chat opens where it lives, beside its thread.
                openTask = Task { await state.revealCodeSideChat(thread) }
                return
            }
            #endif
            openTask = Task { await state.selectCodeThread(thread) }
            return
        }
        openTask = Task { [weak state] in
            guard let state else { return }
            await state.refreshCodeState()
            guard !Task.isCancelled else { return }
            if let thread = state.codeThreads.first(where: { $0.id == threadId }) {
                await state.selectCodeThread(thread)
                return
            }
            // On a cold launch the local bridge may still be starting up; retry once briefly before surfacing an error.
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            await state.refreshCodeState()
            guard !Task.isCancelled else { return }
            guard let thread = state.codeThreads.first(where: { $0.id == threadId }) else {
                state.showError(L("Couldn't find the thread for this notification. It may have been deleted or hasn't synced yet."))
                return
            }
            await state.selectCodeThread(thread)
        }
    }

    #if os(macOS)
    private func activateMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = findMainWindow(requiringVisibleOrMiniaturized: true) {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            return
        }
        if let mainWindowOpener {
            mainWindowOpener()
            return
        }
        if let window = findMainWindow(requiringVisibleOrMiniaturized: false) {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func findMainWindow(requiringVisibleOrMiniaturized: Bool) -> NSWindow? {
        NSApp.windows.first(where: { window in
            guard window.canBecomeMain else { return false }
            if requiringVisibleOrMiniaturized && !window.isVisible && !window.isMiniaturized {
                return false
            }
            if let raw = window.identifier?.rawValue {
                if raw == "main" || raw.hasPrefix("main-") || raw.hasPrefix("main.") {
                    return true
                }
            }
            return window.title == "Morph Code"
        })
    }
    #endif

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let presentation = MorphLocalNotificationPolicy.foregroundPresentation(
            hasNotificationSound: notification.request.content.sound != nil
        )
        var options: UNNotificationPresentationOptions = []
        if presentation.banner { options.insert(.banner) }
        if presentation.list { options.insert(.list) }
        if presentation.sound { options.insert(.sound) }
        completionHandler(options)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        defer { completionHandler() }
        guard response.actionIdentifier != UNNotificationDismissActionIdentifier else { return }
        let userInfo = response.notification.request.content.userInfo
        guard let target = MorphNotificationTarget(userInfo: userInfo) else { return }
        Task { @MainActor in
            self.open(target)
        }
    }
}
