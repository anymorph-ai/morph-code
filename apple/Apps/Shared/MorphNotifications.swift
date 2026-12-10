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
        playSound(for: event.kind, state: state)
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
        content.sound = nil

        let request = UNNotificationRequest(
            identifier: "morph-code-\(event.kind.rawValue)-\(event.threadId)-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        Task {
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    private func playSound(for kind: CodeNotificationEvent.Kind, state: MorphAppState) {
        guard state.codeNotificationSoundEnabled else { return }
        let name: String = switch kind {
        case .turnCompleted: "Glass"
        case .turnFailed: "Basso"
        case .approvalRequired, .questionRequired: "Ping"
        }
        NSSound(named: NSSound.Name(name))?.play()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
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
