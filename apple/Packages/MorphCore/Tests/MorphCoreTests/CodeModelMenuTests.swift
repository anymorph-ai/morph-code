import XCTest
@testable import MorphCore

final class CodeModelMenuTests: XCTestCase {
    override func invokeTest() {
        MorphLocalization.withLanguage(.en) { super.invokeTest() }
    }

    private func option(_ id: String, _ name: String, _ provider: String, available: Bool? = true, reason: String? = nil) -> CodeModelOption {
        CodeModelOption(id: id, name: name, provider: provider, detail: "", available: available, unavailableReason: reason)
    }

    private var liveOptions: [CodeModelOption] {
        [
            option("auto", "Auto", "auto"),
            option("orchestrator", "Orchestrator", "orchestrator"),
            option("agy/gemini-4-neon-medium", "Gemini 4 Neon Medium", "antigravity"),
            option("agy/gemini-4-neon-high", "Gemini 4 Neon High", "antigravity"),
            option("agy/gemini-4-neon-xhigh", "Gemini 4 Neon XHigh", "antigravity"),
            option("agy/gemini-4-carbon-high", "Gemini 4 Carbon High", "antigravity"),
            option("agy/gemini-helium-high", "Gemini Helium High", "antigravity"),
            option("agy/gemini-pro-orchestrator-neon", "Gemini Pro Orchestrator Neon", "antigravity"),
            option("agy/gemini-3.8-flash-high", "Gemini 3.8 Flash High", "antigravity"),
            option("agy/claude-opus-5-5", "Claude Opus 5 5", "antigravity"),
            option("claude/claude-opus-5-5", "Claude Opus 5.5", "claude"),
            option("claude/claude-sonnet-5-5", "Claude Sonnet 5.5", "claude"),
            option("claude/claude-fable-5-2", "Claude Fable 5.2", "claude"),
            option("codex/gpt-6.3-astra", "GPT-6.3 Astra", "codex"),
            option("codex/gpt-6.2-sol", "GPT-6.2 Sol", "codex"),
            option("deepseek/deepseek-v4.1-flash-ultrafast", "DeepSeek Ultrafast", "deepseek", available: false, reason: ""),
            option("deepseek/deepseek-v4.1-flash-eco", "DeepSeek Eco", "deepseek", available: false, reason: ""),
            option("ollama/qwen3-coder", "Qwen3 Coder", "ollama"),
        ]
    }

    func testListsEachAgyModelOnceWithoutItsEffortTier() {
        let sections = CodeModelMenu.sections(liveOptions, selection: "agy/gemini-4-neon-high")
        let agyInMain = sections.main.flatMap(\.options).filter { $0.provider == "antigravity" }
        XCTAssertEqual(agyInMain.map(\.id), ["agy/gemini-4-neon-medium", "agy/gemini-helium-high"])
        XCTAssertEqual(agyInMain.map(CodeModelMenu.name), ["Gemini 4 Neon", "Gemini Helium"])
    }

    func testGroupsMainMenuByBestStandardFrontierAndCustomProviders() {
        let sections = CodeModelMenu.sections(liveOptions, selection: "auto")
        XCTAssertEqual(sections.auto?.id, "auto")
        XCTAssertEqual(sections.main.map(\.provider), ["tier:best", "tier:standard", "tier:frontier", "ollama"])
        XCTAssertEqual(sections.main[0].options.map(\.id), [
            "orchestrator",
            "agy/gemini-4-neon-medium",
            "claude/claude-opus-5-5",
        ])
        XCTAssertEqual(sections.main[1].options.map(\.id), [
            "agy/gemini-helium-high",
            "claude/claude-sonnet-5-5",
            "deepseek/deepseek-v4.1-flash-ultrafast",
            "deepseek/deepseek-v4.1-flash-eco",
        ])
        XCTAssertEqual(sections.main[2].options.map(\.id), [
            "claude/claude-fable-5-2",
            "codex/gpt-6.3-astra",
        ])
        XCTAssertEqual(sections.main[3].options.map(\.id), ["ollama/qwen3-coder"])
        XCTAssertEqual(sections.more.flatMap(\.options).map(CodeModelMenu.name), [
            "Gemini Pro Orchestrator Neon",
            "Gemini 3.8 Flash",
            "GPT-6.2 Sol",
        ])
    }

    func testTheChosenExtraModelStaysInTheMainList() {
        let sections = CodeModelMenu.sections(liveOptions, selection: "agy/gemini-4-carbon-high")
        XCTAssertTrue(sections.main.flatMap(\.options).contains { $0.id == "agy/gemini-4-carbon-high" })
        XCTAssertFalse(sections.more.flatMap(\.options).contains { $0.id == "agy/gemini-4-carbon-high" })
    }

    func testCatalogSplitsCleanlyIntoTiersWithExtrasInMore() {
        let sections = CodeModelMenu.sections(CodeModelOption.catalog, selection: "agy/gemini-4-neon-medium")
        XCTAssertEqual(sections.main.map(\.title), ["Best", "Standard", "Frontier"])
        XCTAssertEqual(sections.main[0].options.map(\.id), ["orchestrator", "agy/gemini-4-neon-medium", "claude/claude-opus-5-5"])
        XCTAssertEqual(sections.main[1].options.map(\.id), ["agy/gemini-helium-high", "claude/claude-sonnet-5-5", "deepseek/deepseek-v4.1-flash-ultrafast", "deepseek/deepseek-v4.1-flash-eco"])
        XCTAssertEqual(sections.main[2].options.map(\.id), ["claude/claude-fable-5-2", "codex/gpt-6.3-astra"])
        XCTAssertEqual(sections.more.flatMap(\.options).map(\.id), ["agy/gemini-3.8-flash-high", "codex/gpt-6.2-sol"])
    }

    func testNamesJoinTheVersionAgySplitsAndFormatCuratedNames() {
        XCTAssertEqual(CodeModelMenu.name(option("agy/claude-sonnet-5-5", "Claude Sonnet 5 5", "antigravity")), "Claude Sonnet 5.5")
        XCTAssertEqual(CodeModelMenu.name(option("agy/gemini-4-neon-xhigh", "Gemini 4 Neon XHigh", "antigravity")), "Gemini 4 Neon")
        XCTAssertEqual(CodeModelMenu.name(option("agy/gemini-helium-xhigh", "Gemini Helium XHigh", "antigravity")), "Gemini Helium")
        XCTAssertEqual(CodeModelMenu.name(option("deepseek/deepseek-v4.1-flash-ultrafast", "DeepSeek 4.1 Flash Ultrafast", "deepseek")), "DeepSeek Ultrafast")
        XCTAssertEqual(CodeModelMenu.name(option("deepseek/deepseek-v4.1-flash-eco", "DeepSeek 4.1 Flash Eco", "deepseek")), "DeepSeek Eco")
        XCTAssertEqual(CodeModelMenu.name(of: "codex/gpt-6.3-astra", in: []), "GPT-6.3 Astra")
    }

    func testHarnessModeRespectsProviderSelection() {
        let cfg = CodeHarnessConfig(providerHarnesses: [
            "claude": "morphcode",
            "codex": "native",
        ])
        XCTAssertEqual(cfg.harnessMode(for: "claude"), .morphcode)
        XCTAssertEqual(cfg.harnessMode(for: "codex"), .native)
    }

    func testOffersTheEffortsTheServerListsForTheChosenModel() throws {
        let json = """
        [
          {"id": "claude/claude-opus-5-5", "name": "Claude Opus 5.5", "provider": "claude", "detail": "", "efforts": ["low", "medium", "high", "xhigh", "max"]},
          {"id": "agy/gemini-4-neon-medium", "name": "Gemini 4 Neon Medium", "provider": "antigravity", "detail": "", "efforts": ["medium", "high", "xhigh"]},
          {"id": "codex/gpt-6.2-sol", "name": "GPT-6.2 Sol", "provider": "codex", "detail": "", "efforts": ["low", "medium", "high", "xhigh", "max", "ultra"]},
          {"id": "codex/gpt-6.3-astra", "name": "GPT-6.3 Astra", "provider": "codex", "detail": ""},
          {"id": "deepseek/deepseek-v4.1-flash-eco", "name": "DeepSeek Eco", "provider": "deepseek", "detail": "", "efforts": ["low", "high", "max"]}
        ]
        """
        let options = try JSONDecoder().decode([CodeModelOption].self, from: Data(json.utf8))
        XCTAssertEqual(CodeModelMenu.efforts(of: "claude/claude-opus-5-5", in: options), [.low, .medium, .high, .xhigh, .max])
        XCTAssertEqual(CodeModelMenu.efforts(of: "agy/gemini-4-neon-high", in: options), [.medium, .high, .xhigh])
        XCTAssertEqual(CodeModelMenu.efforts(of: "deepseek/deepseek-v4.1-flash-eco", in: options), [.low, .high, .max])
        XCTAssertEqual(CodeModelMenu.efforts(of: "deepseek/deepseek-v4.1-flash-ultrafast", in: CodeModelOption.catalog), [.low, .high, .max])
        XCTAssertEqual(CodeModelMenu.efforts(of: "deepseek/deepseek-v4.1-flash-eco", in: CodeModelOption.catalog), [.low, .high, .max])
        XCTAssertEqual(CodeModelMenu.efforts(of: "codex/gpt-6.2-sol", in: options), [.low, .medium, .high, .xhigh, .max])
        XCTAssertEqual(CodeModelMenu.efforts(of: "codex/gpt-6.3-astra", in: options), [.low, .medium, .high, .xhigh])
    }

    func testOrchestratorOptionsIncludeGpt63AstraAndPreferLiveMetadata() {
        let fallbacks = CodeModelMenu.orchestratorOptions(in: [])
        XCTAssertEqual(fallbacks.map(\.id), [
            "agy/gemini-4-neon-medium",
            "agy/gemini-pro-orchestrator-neon",
            "claude/claude-opus-5-5",
            "claude/claude-fable-5-2",
            "codex/gpt-6.3-astra",
        ])
        XCTAssertEqual(fallbacks.last?.name, "GPT-6.3 Astra")
        let liveAstra = option("codex/gpt-6.3-astra", "GPT-6.3 Astra", "codex", available: false, reason: "Rate limited")
        let resolved = CodeModelMenu.orchestratorOptions(in: [liveAstra])
        XCTAssertEqual(resolved.last?.available, false)
        XCTAssertEqual(resolved.last?.unavailableReason, "Rate limited")
    }

    func testAnEffortTheNextModelLacksMovesToItsNearestLevel() {
        XCTAssertEqual(CodeReasoningEffort.max.nearest(in: [.low, .medium, .high, .xhigh]), .xhigh)
        XCTAssertEqual(CodeReasoningEffort.max.nearest(in: [.high]), .high)
        XCTAssertEqual(CodeReasoningEffort.medium.nearest(in: [.low, .high, .max]), .high)
        XCTAssertEqual(CodeReasoningEffort.low.nearest(in: []), .low)
    }
}
