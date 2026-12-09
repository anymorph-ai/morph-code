import Foundation

/// How Morph Code organizes its model picker: Auto at top, then compact capability tiers (`Best`, `Standard`),
/// optional user-registered custom providers, and remaining models under "More models".
public enum CodeModelMenu {
    /// A named group of models (a tier like `Best`/`Standard`, or a provider group).
    public struct EngineGroup: Identifiable, Equatable, Sendable {
        public let provider: String
        public let title: String?
        public let options: [CodeModelOption]

        public init(provider: String, title: String? = nil, options: [CodeModelOption]) {
            self.provider = provider
            self.title = title
            self.options = options
        }

        public var id: String { provider }

        /// Why every model in a single-engine group cannot run now. Mixed-provider tier groups show status per item.
        public var status: String? {
            let distinctProviders = Set(options.map { $0.provider.lowercased() })
            guard distinctProviders.count == 1 else { return nil }
            return options.lazy.compactMap(CodeModelMenu.unavailableReason).first
        }
    }

    /// A model menu's rows: Auto, tiered main groups, and the rest under More models.
    public struct Sections: Equatable, Sendable {
        public let auto: CodeModelOption?
        public let main: [EngineGroup]
        public let more: [EngineGroup]
    }

    private static let bestOrder: [String] = [
        "orchestrator",
        "agy/gemini-4-neon",
        "claude/claude-opus-5-5",
        "codex/gpt-6.2-astra",
    ]

    private static let standardOrder: [String] = [
        "claude/claude-sonnet-5-5",
        "codex/gpt-6.2-sol",
        "agy/gemini-3.8-flash",
        "deepseek/deepseek-v4.1-flash-eco",
    ]

    /// Curated short descriptions for built-in models.
    private static var purposes: [String: String] {
        [
            "auto": "Automatically picks an available configured engine",
            "orchestrator": L("Decomposes tasks and delegates to parallel workers"),
            "agy/gemini-4-neon": "Balanced flagship via official agy CLI (ACP)",
            "agy/gemini-pro-orchestrator-neon": "Antigravity orchestrator via official agy CLI",
            "agy/gemini-3.8-flash": "Fast everyday iterations via official agy CLI",
            "claude/claude-opus-5-5": L("Complex debugging and deep reasoning"),
            "claude/claude-sonnet-5-5": L("Fast everyday coding and reviews"),
            "claude/claude-fable-5-2": L("Architecture and long autonomous runs"),
            "codex/gpt-6.2-astra": "Strong multi-step coding and refactoring",
            "codex/gpt-6.2-sol": "Fast coding and edits",
            "deepseek/deepseek-v4.1-flash-eco": "Lightweight edits at low cost",
        ]
    }

    /// Explicit clean display names for curated models.
    private static let displayNames: [String: String] = [
        "agy/gemini-4-neon": "Gemini 4 Neon",
        "agy/gemini-pro-orchestrator-neon": "Gemini Pro Orchestrator Neon",
        "agy/gemini-3.8-flash": "Gemini 3.8 Flash",
        "deepseek/deepseek-v4.1-flash-eco": "DeepSeek 4.1 Flash Eco",
    ]

    private static let builtinProviders: Set<String> = ["auto", "orchestrator", "agy", "antigravity", "claude", "codex", "deepseek"]
    private static let agyTiers: [String] = ["xhigh", "high", "medium", "low"]

    /// Splits a model list into Auto, tiered main groups (`Best`, `Standard`, plus user custom providers),
    /// and all remaining built-in models under `more`.
    public static func sections(_ options: [CodeModelOption], selection: String) -> Sections {
        var families = Set<String>()
        let deduped = options.filter { families.insert(family($0.id)).inserted }
        let auto = deduped.first { $0.id == "auto" }
        let candidates = deduped.filter { $0.id != "auto" }

        var byFamily: [String: CodeModelOption] = [:]
        for opt in candidates {
            byFamily[family(opt.id)] = opt
        }

        var usedFamilies = Set<String>()
        func pick(_ order: [String]) -> [CodeModelOption] {
            order.compactMap { fam in
                guard let opt = byFamily[fam] else { return nil }
                usedFamilies.insert(fam)
                return opt
            }
        }

        let best = pick(bestOrder)
        let standard = pick(standardOrder)

        var main: [EngineGroup] = []
        if !best.isEmpty {
            main.append(EngineGroup(provider: "tier:best", title: L("Best"), options: best))
        }
        if !standard.isEmpty {
            main.append(EngineGroup(provider: "tier:standard", title: L("Standard"), options: standard))
        }

        let remaining = candidates.filter { !usedFamilies.contains(family($0.id)) }
        let custom = remaining.filter { !builtinProviders.contains($0.provider.lowercased()) }
        if !custom.isEmpty {
            main.append(contentsOf: groups(custom))
        }

        let builtinExtras = remaining.filter { builtinProviders.contains($0.provider.lowercased()) }
        if let selectedExtra = builtinExtras.first(where: { isSameModel($0.id, selection) }) {
            main.append(EngineGroup(provider: selectedExtra.provider, options: [selectedExtra]))
        }
        let moreList = builtinExtras.filter { !isSameModel($0.id, selection) }

        return Sections(
            auto: auto,
            main: main,
            more: groups(moreList)
        )
    }

    /// Strips effort tier suffixes from `agy/` model ids so `agy/gemini-4-neon-high` and `-medium` group as one family.
    public static func family(_ id: String) -> String {
        guard id.hasPrefix("agy/") else { return id }
        for tier in agyTiers where id.hasSuffix("-" + tier) {
            return String(id.dropLast(tier.count + 1))
        }
        return id
    }

    public static func isSameModel(_ a: String, _ b: String) -> Bool {
        family(a) == family(b)
    }

    public static func current(_ selection: String, in options: [CodeModelOption]) -> CodeModelOption? {
        options.first { isSameModel($0.id, selection) }
    }

    public static func name(_ option: CodeModelOption) -> String {
        if let override = displayNames[family(option.id)] {
            return override
        }
        return option.name
    }

    public static func name(of id: String, in options: [CodeModelOption]) -> String {
        if let override = displayNames[family(id)] {
            return override
        }
        if let option = current(id, in: options) {
            return name(option)
        }
        return CodeModelOption.displayName(for: id)
    }

    public static func efforts(of selection: String, in options: [CodeModelOption]) -> [CodeReasoningEffort] {
        current(selection, in: options)?.effortLevels ?? CodeReasoningEffort.legacyLevels
    }

    public static func purpose(_ option: CodeModelOption) -> String? {
        purposes[family(option.id)]
    }

    public static func unavailableReason(_ option: CodeModelOption) -> String? {
        guard option.available == false else { return nil }
        let reason = option.unavailableReason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return reason.isEmpty ? "Unavailable" : reason
    }

    private static func groups(_ options: [CodeModelOption]) -> [EngineGroup] {
        var providers: [String] = []
        var byProvider: [String: [CodeModelOption]] = [:]
        for option in options {
            if byProvider[option.provider] == nil {
                providers.append(option.provider)
            }
            byProvider[option.provider, default: []].append(option)
        }
        return providers.map { EngineGroup(provider: $0, options: byProvider[$0] ?? []) }
    }
}
