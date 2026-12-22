import Foundation
import MorphCore

// MARK: - Local notification preferences & navigation helpers

extension MorphAppState {
    public func isCodeNotificationEnabled(for kind: CodeNotificationEvent.Kind) -> Bool {
        guard codeNotificationsEnabled else { return false }
        switch kind {
        case .turnCompleted: return codeNotifyTurnDone
        case .turnFailed: return codeNotifyTurnFailed
        case .approvalRequired, .questionRequired: return codeNotifyAttention
        }
    }

    /// Attention statuses of active, non-snoozed Morph Code threads.
    var activeCodeAttentionStatuses: [CodeThreadVisualStatus] {
        let now = Date()
        let activeSchedules = activeCodeScheduleIds
        return listedCodeThreads.compactMap { thread in
            guard thread.isActiveForTriage(now: now, activeScheduleIds: activeSchedules) else { return nil }
            let status = codeVisualStatus(of: thread)
            return status.needsAttention ? status : nil
        }
    }

    /// Closes transient overlays so deep links land cleanly on the target thread or composer.
    func dismissNavigationOverlaysForDeepLink() {
        isSettingsPresented = false
        isCommandPalettePresented = false
        isCodeArchivePresented = false
    }
}
