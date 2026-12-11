import Foundation
import UserNotifications
import AppKit
import MorphCore

/// Desktop notifications for Morph Code: turn completed, turn failed, or pending approval/question.
/// Runs safely as a no-op outside a signed `.app` bundle (unit tests, `swift run`).
@MainActor
final class MorphNotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = MorphNotificationManager()

    private weak var state: MorphAppState?
    private var isConfigured = false
    private var hasRequestedAuthorization = false

    private var canUseNotificationCenter: Bool {
        guard let identifier = Bundle.main.bundleIdentifier, !identifier.isEmpty else { return false }
        return Bundle.main.bundleURL.pathExtension == "app"
    }

    private override init() {
        super.init()
    }

    func configure(state: MorphAppState) {
        self.state = state
        state.codeOnNotificationEvent = { [weak self, weak state] event in
            guard let self, let state else { return }
            MainActor.assumeIsolated {
                self.deliver(event, state: state)
            }
        }
        guard !isConfigured else { return }
        isConfigured = true
        guard canUseNotificationCenter else { return }
        UNUserNotificationCenter.current().delegate = self
        requestAuthorizationIfNeeded()
    }

    func requestAuthorizationIfNeeded() {
        guard canUseNotificationCenter, !hasRequestedAuthorization else { return }
        hasRequestedAuthorization = true
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        }
    }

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
        content.body = cleanBody.isEmpty ? "Thread updated." : cleanBody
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

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let presentation = MorphLocalNotificationPolicy.foregroundPresentation(
            hasNotificationSound: notification.request.content.sound != nil
        )
        var options: UNNotificationPresentationOptions = []
        if presentation.banner { options.insert(.banner) }
        if presentation.list { options.insert(.list) }
        if presentation.sound { options.insert(.sound) }
        return options
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let threadId = response.notification.request.content.userInfo["threadId"] as? String
        await MainActor.run {
            NSApp.activate(ignoringOtherApps: true)
            if let threadId, !threadId.isEmpty, let state = self.state,
               let thread = state.codeThreads.first(where: { $0.id == threadId }) {
                if thread.isSideChat {
                    Task { await state.revealCodeSideChat(thread) }
                } else {
                    Task { await state.selectCodeThread(thread) }
                }
            }
        }
    }
}
