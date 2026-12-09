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
            option("claude/claude-opus-5-5", "Claude Opus 5.5", "claude"),
            option("claude/claude-sonnet-5-5", "Claude Sonnet 5.5", "claude"),
            option("claude/claude-fable-5-2", "Claude Fable 5.2", "claude"),
            option("codex/gpt-6.2-astra", "GPT-6.2 Astra", "codex"),
            option("codex/gpt-6.2-sol", "GPT-6.2 Sol", "codex"),
            option("deepseek/deepseek-v4.1-flash-eco", "DeepSeek 4.1 Flash Eco", "deepseek", available: false, reason: ""),
            option("ollama/qwen3-coder", "Qwen3 Coder", "ollama"),
        ]
    }

    func testGroupsMainMenuByBestStandardAndCustomProviders() {
        let sections = CodeModelMenu.sections(liveOptions, selection: "auto")
        XCTAssertEqual(sections.auto?.id, "auto")
        XCTAssertEqual(sections.main.map(\.provider), ["tier:best", "tier:standard", "ollama"])
        XCTAssertEqual(sections.main[0].options.map(\.id), [
            "orchestrator",
            "claude/claude-opus-5-5",
            "codex/gpt-6.2-astra",
        ])
        XCTAssertEqual(sections.main[1].options.map(\.id), [
            "claude/claude-sonnet-5-5",
            "codex/gpt-6.2-sol",
            "deepseek/deepseek-v4.1-flash-eco",
        ])
        XCTAssertEqual(sections.main[2].options.map(\.id), ["ollama/qwen3-coder"])
        XCTAssertEqual(sections.more.flatMap(\.options).map(\.id), ["claude/claude-fable-5-2"])
    }

    func testTheChosenExtraModelStaysInTheMainList() {
        let sections = CodeModelMenu.sections(liveOptions, selection: "claude/claude-fable-5-2")
        XCTAssertTrue(sections.main.flatMap(\.options).contains { $0.id == "claude/claude-fable-5-2" })
        XCTAssertFalse(sections.more.flatMap(\.options).contains { $0.id == "claude/claude-fable-5-2" })
    }

    func testCatalogSplitsCleanlyIntoTiersWithExtrasInMore() {
        let sections = CodeModelMenu.sections(CodeModelOption.catalog, selection: "claude/claude-sonnet-5-5")
        XCTAssertEqual(sections.main.map(\.title), ["Best", "Standard"])
        XCTAssertEqual(sections.main[0].options.map(\.id), ["orchestrator", "claude/claude-opus-5-5", "codex/gpt-6.2-astra"])
        XCTAssertEqual(sections.main[1].options.map(\.id), ["claude/claude-sonnet-5-5", "codex/gpt-6.2-sol", "deepseek/deepseek-v4.1-flash-eco"])
        XCTAssertEqual(sections.more.flatMap(\.options).map(\.id), ["claude/claude-fable-5-2"])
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
          {"id": "codex/gpt-6.2-sol", "name": "GPT-6.2 Sol", "provider": "codex", "detail": "", "efforts": ["low", "medium", "high", "xhigh", "max", "ultra"]},
          {"id": "codex/gpt-6.2-astra", "name": "GPT-6.2 Astra", "provider": "codex", "detail": ""},
          {"id": "deepseek/deepseek-v4.1-flash-eco", "name": "DeepSeek Eco", "provider": "deepseek", "detail": "", "efforts": ["low", "high", "max"]}
        ]
        """
        let options = try JSONDecoder().decode([CodeModelOption].self, from: Data(json.utf8))
        XCTAssertEqual(CodeModelMenu.efforts(of: "claude/claude-opus-5-5", in: options), [.low, .medium, .high, .xhigh, .max])
        XCTAssertEqual(CodeModelMenu.efforts(of: "deepseek/deepseek-v4.1-flash-eco", in: options), [.low, .high, .max])
        XCTAssertEqual(CodeModelMenu.efforts(of: "deepseek/deepseek-v4.1-flash-eco", in: CodeModelOption.catalog), [.low, .high, .max])
        XCTAssertEqual(CodeModelMenu.efforts(of: "codex/gpt-6.2-sol", in: options), [.low, .medium, .high, .xhigh, .max])
        XCTAssertEqual(CodeModelMenu.efforts(of: "codex/gpt-6.2-astra", in: options), [.low, .medium, .high, .xhigh])
    }

    func testAnEffortTheNextModelLacksMovesToItsNearestLevel() {
        XCTAssertEqual(CodeReasoningEffort.max.nearest(in: [.low, .medium, .high, .xhigh]), .xhigh)
        XCTAssertEqual(CodeReasoningEffort.max.nearest(in: [.high]), .high)
        XCTAssertEqual(CodeReasoningEffort.medium.nearest(in: [.low, .high, .max]), .high)
        XCTAssertEqual(CodeReasoningEffort.low.nearest(in: []), .low)
    }
}
