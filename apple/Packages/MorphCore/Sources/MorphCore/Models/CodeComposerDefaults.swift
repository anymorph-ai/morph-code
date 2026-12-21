import Foundation

/// Persists the member's last-chosen Morph Code default model and per-engine default reasoning effort locally
/// and syncs them across Mac and mobile via `morphcode` harness settings / state snapshots.
public struct CodeComposerDefaults: Codable, Equatable, Sendable {
    public static let defaultModelKey = "ai.anymorph.morph.codeDefaultModel"
    public static let defaultEffortByModelKey = "ai.anymorph.morph.codeDefaultEffortByModel"
    public static let fallbackModel = "auto"

    public var defaultModel: String
    public var effortByModel: [String: CodeReasoningEffort]

    private enum CodingKeys: String, CodingKey {
        case defaultModel
        case effortByModel
    }

    public init(
        defaultModel: String = Self.fallbackModel,
        effortByModel: [String: CodeReasoningEffort] = [:]
    ) {
        let trimmed = defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.defaultModel = trimmed.isEmpty ? Self.fallbackModel : trimmed
        var normalized: [String: CodeReasoningEffort] = [:]
        for (key, value) in effortByModel {
            let normKey = Self.effortKey(for: key)
            if !normKey.isEmpty {
                normalized[normKey] = value
            }
        }
        self.effortByModel = normalized
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawModel = try container.decodeIfPresent(String.self, forKey: .defaultModel) ?? ""
        let rawEfforts = try container.decodeIfPresent([String: String].self, forKey: .effortByModel) ?? [:]
        var parsed: [String: CodeReasoningEffort] = [:]
        for (k, v) in rawEfforts {
            if let effort = CodeReasoningEffort(rawValue: v.lowercased()) {
                let normKey = Self.effortKey(for: k)
                if !normKey.isEmpty {
                    parsed[normKey] = effort
                }
            }
        }
        self.init(defaultModel: rawModel, effortByModel: parsed)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(defaultModel, forKey: .defaultModel)
        try container.encode(encodedEffortByModel, forKey: .effortByModel)
    }

    public var encodedEffortByModel: [String: String] {
        effortByModel.mapValues(\.rawValue)
    }

    /// Merges server-synced defaults into local state (e.g. Mac ↔ iOS sync).
    /// When `preferRemote` is true (no local unsynced write is pending), server values take precedence;
    /// otherwise only missing local entries are filled. Returns true if anything changed.
    @discardableResult
    public mutating func merge(remote: CodeComposerDefaults, preferRemote: Bool) -> Bool {
        var changed = false
        let remoteModel = remote.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remoteModel.isEmpty {
            let shouldTakeModel = (preferRemote && remoteModel != defaultModel)
                || (defaultModel == Self.fallbackModel && remoteModel != Self.fallbackModel)
            if shouldTakeModel {
                defaultModel = remoteModel
                changed = true
            }
        }
        for (key, effort) in remote.effortByModel {
            let normKey = Self.effortKey(for: key)
            guard !normKey.isEmpty else { continue }
            if preferRemote {
                if effortByModel[normKey] != effort {
                    effortByModel[normKey] = effort
                    changed = true
                }
            } else if effortByModel[normKey] == nil {
                effortByModel[normKey] = effort
                changed = true
            }
        }
        return changed
    }

    /// Canonical key for per-model effort storage (e.g. `agy/gemini-4-neon-high` -> `agy/gemini-4-neon`).
    public static func effortKey(for modelId: String) -> String {
        let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return CodeModelMenu.family(trimmed).lowercased()
    }

    public static func load(from defaults: UserDefaults = .standard) -> CodeComposerDefaults {
        let savedModel = defaults.string(forKey: defaultModelKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let model = (savedModel?.isEmpty == false) ? savedModel! : fallbackModel

        var efforts: [String: CodeReasoningEffort] = [:]
        if let rawDict = defaults.dictionary(forKey: defaultEffortByModelKey) as? [String: String] {
            for (k, v) in rawDict {
                if let parsed = CodeReasoningEffort(rawValue: v) {
                    let normKey = effortKey(for: k)
                    if !normKey.isEmpty {
                        efforts[normKey] = parsed
                    }
                }
            }
        }
        return CodeComposerDefaults(defaultModel: model, effortByModel: efforts)
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(defaultModel, forKey: Self.defaultModelKey)
        let rawDict = effortByModel.mapValues(\.rawValue)
        defaults.set(rawDict, forKey: Self.defaultEffortByModelKey)
    }

    /// Records the user's chosen model as the local default. Returns true if it changed.
    @discardableResult
    public mutating func rememberModel(_ modelId: String) -> Bool {
        let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard defaultModel != trimmed else { return false }
        defaultModel = trimmed
        return true
    }

    /// Records the user's chosen effort for the given model family. Returns true if it changed.
    @discardableResult
    public mutating func rememberEffort(_ effort: CodeReasoningEffort, for modelId: String) -> Bool {
        let key = Self.effortKey(for: modelId)
        guard !key.isEmpty else { return false }
        guard effortByModel[key] != effort else { return false }
        effortByModel[key] = effort
        return true
    }

    /// Returns the preferred effort for `modelId`: the last effort saved for that model family if any,
    /// otherwise `fallback`, clamped to the model's supported effort levels.
    public func preferredEffort(
        for modelId: String,
        in options: [CodeModelOption],
        fallback: CodeReasoningEffort = .medium
    ) -> CodeReasoningEffort {
        let supported = CodeModelMenu.efforts(of: modelId, in: options)
        let key = Self.effortKey(for: modelId)
        let base = (!key.isEmpty ? effortByModel[key] : nil) ?? fallback
        return base.nearest(in: supported)
    }

    /// Whether hydrating `current` thread should adopt the thread's model/effort into the composer.
    /// When the thread is newly selected (e.g. cold start / server restart) and has no explicit pending mid-turn switch
    /// in its draft, the composer must adopt the thread's settings even if the thread is already running.
    public static func shouldAdoptThreadSettingsOnHydration(
        threadSelectionChanged: Bool,
        hasLiveRun: Bool,
        hasPendingSaveTask: Bool,
        hasPendingDraftModel: Bool
    ) -> Bool {
        guard !hasPendingSaveTask else { return false }
        if !hasLiveRun {
            return true
        }
        return threadSelectionChanged && !hasPendingDraftModel
    }
}
