import Foundation

/// How Morph Code organizes its model picker: Auto at top, then compact capability tiers (`Best`, `Standard`, `Frontier`),
/// optional user-registered custom providers, and remaining models under "More models".
/// agy writes the effort tier into its model ids (`gemini-4-neon-high`) while the composer's effort picks the tier
/// morphcode runs, so each such model is listed once and named without its tier.
public enum CodeModelMenu {
    /// A named group of models (a tier like `Best`/`Standard`/`Frontier`, or a provider group).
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

    /// A model menu's rows: Auto, tiered main groups (`Best`, `Standard`, `Frontier`, optional custom providers),
    /// and the rest under More models.
    public struct Sections: Equatable, Sendable {
        public let auto: CodeModelOption?
        public let main: [EngineGroup]
        public let more: [EngineGroup]
    }

    private static let agyTiers = ["xhigh", "high", "medium", "low"]

    private static let bestOrder: [String] = [
        "orchestrator",
        "agy/gemini-4-neon",
        "claude/claude-opus-5-5",
    ]

    private static let standardOrder: [String] = [
        "agy/gemini-helium",
        "claude/claude-sonnet-5-5",
        "deepseek/deepseek-v4.1-flash-ultrafast",
        "deepseek/deepseek-v4.1-flash-eco",
    ]

    private static let frontierOrder: [String] = [
        "claude/claude-fable-5-2",
        "codex/gpt-6.3-astra",
    ]

    /// Curated short descriptions for built-in models.
    private static var purposes: [String: String] {
        [
            "auto": L("Automatically picks an available configured engine"),
            "orchestrator": L("Decomposes tasks and delegates to parallel workers"),
            "agy/gemini-4-neon": L("Balanced default model"),
            "agy/gemini-helium": L("Standard coding tasks"),
            "agy/gemini-3.8-flash": L("Fastest responses"),
            "agy/gemini-pro-orchestrator-neon": L("Optimized for Antigravity Orchestrator"),
            "claude/claude-opus-5-5": L("Complex debugging and deep reasoning"),
            "claude/claude-sonnet-5-5": L("Fast everyday coding and reviews"),
            "claude/claude-fable-5-2": L("Architecture and long autonomous runs"),
            "codex/gpt-6.3-astra": L("Deep coding, research, and analysis"),
            "codex/gpt-6.2-sol": L("Fast coding and edits"),
            "deepseek/deepseek-v4.1-flash-ultrafast": L("Fast edits with low latency"),
            "deepseek/deepseek-v4.1-flash-eco": L("Simple edits at low cost"),
        ]
    }

    /// Explicit clean display names for curated models.
    private static let displayNames: [String: String] = [
        "codex/gpt-6.3-astra": "GPT-6.3 Astra",
        "deepseek/deepseek-v4.1-flash-ultrafast": "DeepSeek Ultrafast",
        "deepseek/deepseek-v4.1-flash-eco": "DeepSeek Eco",
    ]

    /// Curated agy model families kept visible (strips duplicate agy-proxied Claude/GPT models and
    /// extraneous variants like Argon, Carbon, or bare Gemini Pro Orchestrator).
    private static let allowedAgyFamilies: Set<String> = [
        "agy/gemini-4-neon",
        "agy/gemini-helium",
        "agy/gemini-3.8-flash",
        "agy/gemini-pro-orchestrator-neon",
    ]

    /// Whether an agy-reported model should be hidden from menus (unless currently selected).
    public static func isHiddenAgyVariant(_ option: CodeModelOption) -> Bool {
        guard option.id.lowercased().hasPrefix("agy/") else { return false }
        return !allowedAgyFamilies.contains(family(option.id).lowercased())
    }

    private static let builtinProviders: Set<String> = ["auto", "orchestrator", "agy", "antigravity", "claude", "codex", "deepseek"]

    /// Splits a model list into Auto, tiered main groups (`Best`, `Standard`, `Frontier`, plus user custom providers),
    /// and all remaining built-in models under `more`.
    public static func sections(_ options: [CodeModelOption], selection: String) -> Sections {
        var families = Set<String>()
        let deduped = options.filter { families.insert(family($0.id)).inserted }
        let auto = deduped.first { $0.id == "auto" }
        let candidates = deduped.filter { opt in
            guard opt.id != "auto" else { return false }
            if isHiddenAgyVariant(opt) {
                return isSameModel(opt.id, selection)
            }
            return true
        }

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
        let frontier = pick(frontierOrder)

        var main: [EngineGroup] = []
        if !best.isEmpty {
            main.append(EngineGroup(provider: "tier:best", title: L("Best"), options: best))
        }
        if !standard.isEmpty {
            main.append(EngineGroup(provider: "tier:standard", title: L("Standard"), options: standard))
        }
        if !frontier.isEmpty {
            main.append(EngineGroup(provider: "tier:frontier", title: "Frontier", options: frontier))
        }

        let remaining = candidates.filter { !usedFamilies.contains(family($0.id)) }
        let custom = remaining.filter { !builtinProviders.contains($0.provider.lowercased()) }
        if !custom.isEmpty {
            main.append(contentsOf: groups(custom))
        }

        let builtinExtras = remaining.filter { builtinProviders.contains($0.provider.lowercased()) }
        if let selectedExtra = builtinExtras.first(where: { isSameModel($0.id, selection) }) {
            // Keep a currently selected non-featured model visible up front so the checkmark stays visible.
            main.append(EngineGroup(provider: selectedExtra.provider, options: [selectedExtra]))
        }
        let moreList = builtinExtras.filter { !isSameModel($0.id, selection) }

        return Sections(
            auto: auto,
            main: main,
            more: groups(moreList)
        )
    }

    /// The engines a bare wire id belongs to, as the bridge routes them. A native turn records the id the engine's API
    /// reported, claude-opus-5-5, while its request keeps the menu's claude/claude-opus-5-5.
    private static let wirePrefixes: [(wire: String, engine: String)] = [
        ("claude-", "claude/"), ("gpt-", "codex/"), ("gemini-", "agy/"), ("deepseek-", "deepseek/"),
    ]

    /// The menu's id for a model id, with the engine a bare wire id leaves out: claude-opus-5-5 is
    /// claude/claude-opus-5-5. Ids that already name an engine, and ids of no known engine, stay as they are.
    public static func canonical(_ id: String) -> String {
        guard !id.contains("/") else { return id }
        let lower = id.lowercased()
        guard let match = wirePrefixes.first(where: { lower.hasPrefix($0.wire) }) else { return id }
        return match.engine + id
    }

    /// Strips effort tier suffixes from `agy/` model ids so `agy/gemini-4-neon-high` and `-medium` group as one family.
    public static func family(_ id: String) -> String {
        let id = canonical(id)
        guard id.hasPrefix("agy/") else { return id }
        for tier in agyTiers where id.hasSuffix("-" + tier) {
            return String(id.dropLast(tier.count + 1))
        }
        return id
    }

    /// The effort tier encoded on an agy model id (`agy/gemini-4-neon-xhigh` -> `.xhigh`), or nil.
    public static func encodedEffort(of id: String) -> CodeReasoningEffort? {
        let id = canonical(id)
        guard id.hasPrefix("agy/") else { return nil }
        for tier in agyTiers where id.hasSuffix("-" + tier) {
            return CodeReasoningEffort(rawValue: tier)
        }
        return nil
    }

    /// Resolves the effective effort to display for a model id and explicit effort, omitting effort when the
    /// model itself does not support reasoning effort levels.
    public static func displayEffort(
        for modelId: String,
        explicit: CodeReasoningEffort?,
        in options: [CodeModelOption]
    ) -> CodeReasoningEffort? {
        let candidate = explicit ?? encodedEffort(of: modelId)
        guard let candidate else { return nil }
        guard !efforts(of: modelId, in: options).isEmpty else { return nil }
        return candidate
    }

    public static func isSameModel(_ a: String, _ b: String) -> Bool {
        family(a) == family(b)
    }

    /// The listed model a selection picks, whichever tier of it the selection names.
    public static func current(_ selection: String, in options: [CodeModelOption]) -> CodeModelOption? {
        options.first { isSameModel($0.id, selection) }
    }

    /// A model's name as menus show it. agy names a model after its id, so the name loses the effort tier and gets
    /// its version back: Gemini 4 Neon High is Gemini 4 Neon, and Claude Opus 5 5 is Claude Opus 5.5.
    public static func name(_ option: CodeModelOption) -> String {
        if let override = displayNames[family(option.id)] {
            return override
        }
        return option.id.hasPrefix("agy/") ? tidy(option.name) : option.name
    }

    /// The name of a model id, also when the list no longer has it, as for an older thread's model.
    public static func name(of id: String, in options: [CodeModelOption]) -> String {
        if let override = displayNames[family(id)] {
            return override
        }
        if let option = current(id, in: options) {
            return name(option)
        }
        let name = CodeModelOption.displayName(for: id)
        return id.hasPrefix("agy/") ? tidy(name) : name
    }

    /// The efforts the chosen model runs at, lowest first; empty for a model that takes none.
    public static func efforts(of selection: String, in options: [CodeModelOption]) -> [CodeReasoningEffort] {
        current(selection, in: options)?.effortLevels ?? CodeReasoningEffort.legacyLevels
    }

    /// What a recommended model is for; nil for the others.
    public static func purpose(_ option: CodeModelOption) -> String? {
        purposes[family(option.id)]
    }

    /// Curated models shown in the Orchestrator Model picker, preferring live metadata when available.
    public static func orchestratorOptions(in availableModels: [CodeModelOption]) -> [CodeModelOption] {
        let allowedOrder: [(family: String, fallback: CodeModelOption)] = [
            (
                "agy/gemini-4-neon",
                CodeModelOption(id: "agy/gemini-4-neon-medium", name: "Gemini 4 Neon", provider: "antigravity", detail: L("Balanced default model"))
            ),
            (
                "agy/gemini-pro-orchestrator-neon",
                CodeModelOption(id: "agy/gemini-pro-orchestrator-neon", name: "Gemini Pro Orchestrator Neon", provider: "antigravity", detail: L("Optimized for Antigravity Orchestrator"))
            ),
            (
                "claude/claude-opus-5-5",
                CodeModelOption(id: "claude/claude-opus-5-5", name: "Claude Opus 5.5", provider: "claude", detail: L("Complex debugging and deep reasoning"))
            ),
            (
                "claude/claude-fable-5-2",
                CodeModelOption(id: "claude/claude-fable-5-2", name: "Claude Fable 5.2", provider: "claude", detail: L("Architecture and long autonomous runs"))
            ),
            (
                "codex/gpt-6.3-astra",
                CodeModelOption(id: "codex/gpt-6.3-astra", name: "GPT-6.3 Astra", provider: "codex", detail: L("Deep coding, research, and analysis"))
            ),
        ]
        return allowedOrder.map { entry in
            availableModels.first(where: { family($0.id).lowercased() == entry.family }) ?? entry.fallback
        }
    }

    /// Why a model cannot run now, or nil when it can.
    public static func unavailableReason(_ option: CodeModelOption) -> String? {
        guard option.available == false else { return nil }
        let reason = option.unavailableReason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return reason.isEmpty ? L("Unavailable") : reason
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

    private static func tidy(_ name: String) -> String {
        var words: [String] = []
        for word in name.split(separator: " ").map(String.init) {
            if let last = words.last, last.allSatisfy(\.isNumber), word.allSatisfy(\.isNumber) {
                words[words.count - 1] = last + "." + word
            } else {
                words.append(word)
            }
        }
        if words.count > 1, let last = words.last, agyTiers.contains(last.lowercased()) {
            words.removeLast()
        }
        return words.joined(separator: " ")
    }
}
