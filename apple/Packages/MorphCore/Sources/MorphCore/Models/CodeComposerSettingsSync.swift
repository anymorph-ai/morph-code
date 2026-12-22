import Foundation

/// Keeps a thread's composer settings (model, effort, permission mode) the same on every device that shows it.
public enum CodeComposerSettingsSync {
    /// The model, effort and permission mode a composer is set to.
    public struct Selection: Equatable, Sendable {
        public var model: String
        public var effort: CodeReasoningEffort
        public var accessMode: CodeAccessMode

        public init(model: String, effort: CodeReasoningEffort, accessMode: CodeAccessMode) {
            self.model = model
            self.effort = effort
            self.accessMode = accessMode
        }
    }

    /// The selection the composer should move to after an update to the open thread, or nil to leave it.
    ///
    /// The composer follows when the update changed the thread's model, effort or permission mode, which happens when
    /// another device saved a pick or switched a running turn. It follows only while it still shows what the thread
    /// had before, so a pick made on this device and not yet sent stays. A field the update leaves out is kept.
    public static func followedSelection(
        previous: CodeThread?,
        current: CodeThread,
        composer: Selection
    ) -> Selection? {
        guard let previous, previous.id == current.id else { return nil }
        let modelChanged = previous.model != current.model
        let effortChanged = current.reasoningEffort.map { $0 != previous.reasoningEffort } ?? false
        let accessChanged = current.accessMode.map { $0 != previous.accessMode } ?? false
        guard modelChanged || effortChanged || accessChanged else { return nil }

        let composerShowedPrevious = composer.model == previous.model
            && (previous.reasoningEffort ?? composer.effort) == composer.effort
            && (previous.accessMode ?? composer.accessMode) == composer.accessMode
        guard composerShowedPrevious else { return nil }

        let next = Selection(
            model: current.model,
            effort: current.reasoningEffort ?? composer.effort,
            accessMode: current.accessMode ?? composer.accessMode
        )
        return next == composer ? nil : next
    }
}
