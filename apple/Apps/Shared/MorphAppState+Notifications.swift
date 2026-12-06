import Foundation
import MorphCore

// MARK: - Local notification preferences

extension MorphAppState {
    public func isCodeNotificationEnabled(for kind: CodeNotificationEvent.Kind) -> Bool {
        guard codeNotificationsEnabled else { return false }
        switch kind {
        case .turnCompleted: return codeNotifyTurnDone
        case .turnFailed: return codeNotifyTurnFailed
        case .approvalRequired, .questionRequired: return codeNotifyAttention
        }
    }
}
