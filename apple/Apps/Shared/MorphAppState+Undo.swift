import Foundation
import MorphCore
#if os(iOS)
import UIKit
#endif

extension MorphAppState {
    // MARK: - Undo notices

    /// Whether the last action can still be taken back: its notice is showing and its time has not run out.
    public var canUndoLastAction: Bool {
        guard let offer = pendingUndo else { return false }
        return offer.expiresAt > Date() && notice?.id == offer.noticeId
    }

    /// The action whose notice still offers Undo, which an action of the same kind joins.
    var liveUndoAction: MorphUndoOffer.Action? {
        canUndoLastAction ? pendingUndo?.action : nil
    }

    /// Shows `text` with Undo for `MorphUndoOffer.window` seconds and keeps `action` for it.
    func offerUndo(_ text: String, action: MorphUndoOffer.Action) {
        #if os(macOS)
        let hint: String? = "⌘Z"
        #else
        let hint: String? = nil
        #endif
        let noticeId = showInfo(
            text,
            action: MorphNotice.Action(title: L("Undo"), shortcutHint: hint) { [weak self] in
                Task { await self?.undoLastAction() }
            },
            duration: MorphUndoOffer.window
        )
        pendingUndo = MorphUndoOffer(
            noticeId: noticeId,
            action: action,
            expiresAt: Date().addingTimeInterval(MorphUndoOffer.window)
        )
        #if os(iOS)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
    }

    /// Takes back the last action while its notice shows. It reports whether there was an action to undo.
    @discardableResult
    public func undoLastAction() async -> Bool {
        guard canUndoLastAction, let offer = pendingUndo else {
            pendingUndo = nil
            return false
        }
        pendingUndo = nil
        notice = nil
        switch offer.action {
        case .codeSnooze(let batch):
            await undoCodeThreadSnooze(batch)
        case .codeArchive(let history, let archived):
            await undoCodeThreadArchive(history, archived: archived)
        }
        return true
    }

    /// Drops an Undo for Morph Code threads, when their workspace goes away.
    func forgetCodeUndo() {
        switch pendingUndo?.action {
        case .codeSnooze?, .codeArchive?:
            pendingUndo = nil
        default:
            break
        }
    }
}
