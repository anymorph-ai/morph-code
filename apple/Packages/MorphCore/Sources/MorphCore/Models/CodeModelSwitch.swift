import Foundation

/// A change of model or effort in the middle of a Morph Code thread, which the conversation marks with a divider
/// reading "Gemini 4 Neon High → Claude Opus 5.5 High" above the request that started the new model's turn.
public struct CodeModelSwitch: Equatable, Sendable {
    /// The model and effort the earlier turn ran with, as the composer names them.
    public let from: String
    /// The model and effort the new turn runs with.
    public let to: String
    /// The model ids on each side, for the engine's logo beside each name.
    public let fromModel: String
    public let toModel: String

    public init(from: String, to: String, fromModel: String, toModel: String) {
        self.from = from
        self.to = to
        self.fromModel = fromModel
        self.toModel = toModel
    }

    public var label: String { "\(from) → \(to)" }

    /// The model a turn ran with. The effort is nil for a request stored by a server that did not record it.
    private struct Setting {
        let model: String
        let effort: CodeReasoningEffort?

        /// Whether two settings differ. agy writes its tier into the id, so models compare without it, and a
        /// setting without an effort compares by model only.
        func differs(from other: Setting) -> Bool {
            guard CodeModelMenu.isSameModel(model, other.model) else { return true }
            guard let effort, let otherEffort = other.effort else { return false }
            return effort != otherEffort
        }

        func label(_ options: [CodeModelOption]) -> String {
            let name = CodeModelMenu.name(of: model, in: options)
            guard let effort, !CodeModelMenu.efforts(of: model, in: options).isEmpty else { return name }
            return "\(name) \(effort.label)"
        }
    }

    private static func setting(of message: CodeMessage) -> Setting? {
        guard let model = message.model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else {
            return nil
        }
        return Setting(model: CodeModelMenu.canonical(model), effort: message.reasoningEffort)
    }

    private static func change(from old: Setting, to new: Setting, options: [CodeModelOption]) -> CodeModelSwitch? {
        guard new.differs(from: old) else { return nil }
        let change = CodeModelSwitch(from: old.label(options), to: new.label(options), fromModel: old.model, toModel: new.model)
        // A model that takes no effort reads the same at every effort, which is no switch to show.
        return change.from == change.to ? nil : change
    }

    /// The switches in a thread's messages, keyed by the id of the message the divider sits above: the first request
    /// after the earlier reply, or the reply itself when no request precedes it. Replies record the model and effort
    /// they ran with; a turn still running has only its stored request to compare.
    public static func switches(in messages: [CodeMessage], options: [CodeModelOption]) -> [String: CodeModelSwitch] {
        var result: [String: CodeModelSwitch] = [:]
        var last: Setting?
        var turnStart: CodeMessage?
        for message in messages {
            switch message.role {
            case "user":
                if turnStart == nil { turnStart = message }
            case "assistant":
                guard let current = setting(of: message) else { continue }
                if let last, let change = change(from: last, to: current, options: options) {
                    result[turnStart?.id ?? message.id] = change
                }
                last = current
                turnStart = nil
            default:
                continue
            }
        }
        if let last, let turnStart, let current = setting(of: turnStart),
           let change = change(from: last, to: current, options: options) {
            result[turnStart.id] = change
        }
        return result
    }

    /// The switch for a request just sent with the given model and effort, before the server stores it: from the
    /// last reply's model, or nil when nothing changed or no reply ran yet.
    public static func pending(
        after messages: [CodeMessage],
        model: String,
        effort: CodeReasoningEffort,
        options: [CodeModelOption]
    ) -> CodeModelSwitch? {
        guard let last = messages.last(where: { $0.role == "assistant" && setting(of: $0) != nil }).flatMap(setting(of:)) else {
            return nil
        }
        return change(from: last, to: Setting(model: model, effort: effort), options: options)
    }

    /// Builds a divider model from a `model_switch` timeline block recorded during a running turn.
    public static func fromBlock(_ meta: CodeModelSwitchMeta?, options: [CodeModelOption]) -> CodeModelSwitch? {
        guard let meta,
              let rawFrom = meta.fromModel?.trimmingCharacters(in: .whitespacesAndNewlines), !rawFrom.isEmpty,
              let rawTo = meta.toModel?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTo.isEmpty else {
            return nil
        }
        let old = Setting(model: CodeModelMenu.canonical(rawFrom), effort: meta.fromEffort)
        let new = Setting(model: CodeModelMenu.canonical(rawTo), effort: meta.toEffort)
        return change(from: old, to: new, options: options)
    }

    /// Reports whether the composer's selected model or effort differs from the thread's currently running turn.
    public static func differs(
        activeModel: String,
        activeEffort: CodeReasoningEffort?,
        selectedModel: String,
        selectedEffort: CodeReasoningEffort,
        options: [CodeModelOption]
    ) -> Bool {
        let trimmedActive = activeModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSelected = selectedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedActive.isEmpty, !trimmedSelected.isEmpty else { return false }
        let old = Setting(model: CodeModelMenu.canonical(trimmedActive), effort: activeEffort)
        let new = Setting(model: CodeModelMenu.canonical(trimmedSelected), effort: selectedEffort)
        return change(from: old, to: new, options: options) != nil
    }
}
