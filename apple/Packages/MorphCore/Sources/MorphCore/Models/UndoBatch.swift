import Foundation

/// What one Undo takes back: the items as they were before the action, oldest first, and the item to open again.
///
/// Actions of the same kind made while the last one's notice still shows join its batch, so one Undo takes back all of
/// them. An item changed twice goes back to how it was before the first change. When an action took the open item out
/// of the list, Undo opens it again, but only while the item that opened in its place is still open.
public struct UndoBatch<Entry: Identifiable> where Entry.ID == String {
    /// The items as they were before, oldest action first.
    public private(set) var entries: [Entry] = []
    /// The item that was open when an action took it away, opened again on undo.
    public private(set) var reselectId: String?
    /// The item that opened in its place, or nil when nothing opened.
    public private(set) var fallbackId: String?

    public init() {}

    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }

    /// Adds an item as it was before the action. `movedOn` tells that the action took the open item away and
    /// `selectionAfter` opened in its place.
    public mutating func add(_ entry: Entry, movedOn: Bool, selectionAfter: String?) {
        if !entries.contains(where: { $0.id == entry.id }) {
            entries.append(entry)
        }
        if movedOn {
            reselectId = reselectId ?? entry.id
            fallbackId = selectionAfter
        }
    }

    /// The item Undo opens again given what is open now, or nil to leave the selection alone.
    public func reselection(currentSelection: String?) -> String? {
        guard let reselectId, currentSelection == fallbackId else { return nil }
        return reselectId
    }
}

extension UndoBatch: Sendable where Entry: Sendable {}

/// Unlike a snooze batch, each Code archive gets its own Undo and selection state.
public struct CodeArchiveUndo: Sendable {
    public struct Step: Sendable {
        public let id: String
        public let reopen: Bool
        fileprivate let started: ContinuousClock.Instant
    }

    private var steps: [Step] = []

    public init() {}

    public var isEmpty: Bool { steps.isEmpty }

    /// Responses may arrive out of order, but Undo follows the order of the user's clicks.
    public mutating func record(id: String, at started: ContinuousClock.Instant, reopen: Bool) {
        let position = steps.firstIndex { $0.started > started } ?? steps.endIndex
        steps.insert(Step(id: id, reopen: reopen, started: started), at: position)
    }

    public mutating func popLast() -> Step? { steps.popLast() }
}

/// The words on an Undo notice and on the notice that confirms the undo.
public enum UndoNoticeText {
    /// Morph Code threads put in the archive (`archived`) or brought back to the list.
    public static func codeArchive(count: Int, archived: Bool) -> String {
        if archived {
            return count > 1 ? L("Archived %@ threads.", count) : L("Archived thread.")
        }
        return count > 1 ? L("Unarchived %@ threads.", count) : L("Unarchived thread.")
    }

    /// After Undo of `codeArchive(count:archived:)`.
    public static func codeArchiveUndone(count: Int, archived: Bool) -> String {
        if archived {
            return count > 1 ? L("Undid archive of %@ threads.", count) : L("Undid archive.")
        }
        return count > 1 ? L("Moved %@ threads back to the archive.", count) : L("Moved the thread back to the archive.")
    }

    /// Team conversations archived (`archived`) or restored to the inbox.
    public static func chatArchive(count: Int, archived: Bool) -> String {
        if archived {
            return count > 1 ? L("Archived %@ conversations.", count) : L("Archived conversation.")
        }
        return count > 1 ? L("Restored %@ conversations to Inbox.", count) : L("Restored conversation to Inbox.")
    }

    /// After Undo of `chatArchive(count:archived:)`.
    public static func chatArchiveUndone(count: Int, archived: Bool) -> String {
        if archived {
            return count > 1 ? L("Undid archive of %@ conversations.", count) : L("Undid archive.")
        }
        return count > 1
            ? L("Moved %@ conversations back to the archive.", count)
            : L("Moved the conversation back to the archive.")
    }

    /// Team conversations snoozed. One conversation tells when it comes back: "Snoozed until Tomorrow 9:00 AM."
    public static func chatSnooze(
        count: Int,
        until: Date?,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale? = nil
    ) -> String {
        if count > 1 { return L("Snoozed %@ conversations.", count) }
        if let wake = CodeSnooze.wakeDescription(until: until, now: now, calendar: calendar, locale: locale) {
            return L("Snoozed until %@.", wake)
        }
        return L("Snoozed conversation.")
    }

    /// After Undo of `chatSnooze(count:until:)`.
    public static func chatSnoozeUndone(count: Int) -> String {
        count > 1 ? L("Undid snooze of %@ conversations.", count) : L("Undid snooze__chat")
    }

    /// A snoozed Team conversation brought back now.
    public static var chatUnsnoozed: String { L("Unsnoozed conversation.") }
}
