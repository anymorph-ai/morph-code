import Foundation

/// Canonical draft-storage keys for the Morph Code composer.
///
/// The new-thread compose screen shares a single draft across all projects
/// so text and image/file attachments survive switching projects or visiting
/// existing threads.
public enum CodeComposerDraftKey {
    public static let newThread = "new"

    public static func thread(_ threadId: String) -> String {
        "thread:\(threadId)"
    }

    public static func key(forSelectedThreadId threadId: String?) -> String {
        if let threadId, !threadId.isEmpty {
            return thread(threadId)
        }
        return newThread
    }
}

/// Per-screen draft text and attachments preserved across thread switches.
public struct CodeComposerDraft: Equatable, Sendable {
    public var text: String
    public var attachments: [CodeImageAttachment]

    public init(text: String = "", attachments: [CodeImageAttachment] = []) {
        self.text = text
        self.attachments = attachments
    }

    public var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty
    }
}
