import XCTest
@testable import MorphCore

final class CodeModelSwitchTests: XCTestCase {
    override func invokeTest() {
        MorphLocalization.withLanguage(.en) { super.invokeTest() }
    }

    private let options: [CodeModelOption] = [
        CodeModelOption(id: "codex/gpt-6.2-astra", name: "GPT-6.2 Astra", provider: "codex", detail: "", efforts: ["medium", "high"]),
        CodeModelOption(id: "claude/claude-opus-5-5", name: "Claude Opus 5.5", provider: "claude", detail: "", efforts: ["low", "medium", "high", "xhigh", "max"]),
        CodeModelOption(id: "deepseek/deepseek-v4.1-flash-eco", name: "DeepSeek Eco", provider: "deepseek", detail: "", efforts: []),
    ]

    private func user(_ id: String, model: String? = nil, effort: CodeReasoningEffort? = nil) -> CodeMessage {
        CodeMessage(id: id, threadId: "t", role: "user", content: "q", model: model, reasoningEffort: effort, createdAt: "")
    }

    private func reply(_ id: String, _ model: String, _ effort: CodeReasoningEffort?) -> CodeMessage {
        CodeMessage(id: id, threadId: "t", role: "assistant", content: "a", model: model, reasoningEffort: effort, createdAt: "")
    }

    func testSwitchSitsAboveTheRequestThatStartedTheNewModelsTurn() {
        let messages = [
            user("u1"), reply("a1", "codex/gpt-6.2-astra", .high),
            user("u2"), reply("a2", "claude/claude-opus-5-5", .high),
        ]
        let switches = CodeModelSwitch.switches(in: messages, options: options)
        XCTAssertEqual(switches, ["u2": CodeModelSwitch(from: "GPT-6.2 Astra High", to: "Claude Opus 5.5 High", fromModel: "codex/gpt-6.2-astra", toModel: "claude/claude-opus-5-5")])
        XCTAssertEqual(switches["u2"]?.label, "GPT-6.2 Astra High → Claude Opus 5.5 High")
    }

    func testEffortOnlyChangeIsASwitch() {
        let messages = [
            user("u1"), reply("a1", "claude/claude-opus-5-5", .medium),
            user("u2"), reply("a2", "claude/claude-opus-5-5", .xhigh),
        ]
        XCTAssertEqual(
            CodeModelSwitch.switches(in: messages, options: options)["u2"],
            CodeModelSwitch(from: "Claude Opus 5.5 Medium", to: "Claude Opus 5.5 Extra high", fromModel: "claude/claude-opus-5-5", toModel: "claude/claude-opus-5-5")
        )
    }

    func testSameSettingIsNotASwitch() {
        let messages = [
            user("u1"), reply("a1", "codex/gpt-6.2-astra", .high),
            user("u2"), reply("a2", "codex/gpt-6.2-astra", .high),
        ]
        XCTAssertTrue(CodeModelSwitch.switches(in: messages, options: options).isEmpty)
    }

    func testFirstTurnAndSystemNotesDoNotMakeSwitches() {
        let messages = [
            user("u1"), reply("a1", "claude/claude-opus-5-5", .high),
            CodeMessage(id: "s1", threadId: "t", role: "system", content: "Compacted conversation context.", createdAt: ""),
            user("u2"), reply("a2", "claude/claude-opus-5-5", .high),
        ]
        XCTAssertTrue(CodeModelSwitch.switches(in: messages, options: options).isEmpty)
    }

    func testRequestsSentIntoATurnKeepTheSwitchOnTheFirstRequest() {
        let messages = [
            user("u1"), reply("a1", "codex/gpt-6.2-astra", .high),
            user("u2"), user("u3"), reply("a2", "claude/claude-opus-5-5", .high),
        ]
        XCTAssertEqual(Array(CodeModelSwitch.switches(in: messages, options: options).keys), ["u2"])
    }

    func testARunningTurnSwitchesFromItsStoredRequest() {
        let messages = [
            user("u1"), reply("a1", "codex/gpt-6.2-astra", .high),
            user("u2", model: "claude/claude-opus-5-5", effort: .high),
        ]
        XCTAssertEqual(
            CodeModelSwitch.switches(in: messages, options: options)["u2"],
            CodeModelSwitch(from: "GPT-6.2 Astra High", to: "Claude Opus 5.5 High", fromModel: "codex/gpt-6.2-astra", toModel: "claude/claude-opus-5-5")
        )
    }

    func testARunningTurnFromAnOlderServerComparesTheModelOnly() {
        let sameModel = [user("u1"), reply("a1", "claude/claude-opus-5-5", .high), user("u2", model: "claude/claude-opus-5-5")]
        XCTAssertTrue(CodeModelSwitch.switches(in: sameModel, options: options).isEmpty)

        let newModel = [user("u1"), reply("a1", "codex/gpt-6.2-astra", .high), user("u2", model: "claude/claude-opus-5-5")]
        XCTAssertEqual(
            CodeModelSwitch.switches(in: newModel, options: options)["u2"],
            CodeModelSwitch(from: "GPT-6.2 Astra High", to: "Claude Opus 5.5", fromModel: "codex/gpt-6.2-astra", toModel: "claude/claude-opus-5-5")
        )
    }

    func testPendingRequestSwitchesFromTheLastReply() {
        let messages = [user("u1"), reply("a1", "codex/gpt-6.2-astra", .high)]
        XCTAssertEqual(
            CodeModelSwitch.pending(after: messages, model: "claude/claude-opus-5-5", effort: .high, options: options),
            CodeModelSwitch(from: "GPT-6.2 Astra High", to: "Claude Opus 5.5 High", fromModel: "codex/gpt-6.2-astra", toModel: "claude/claude-opus-5-5")
        )
        XCTAssertNil(CodeModelSwitch.pending(after: messages, model: "codex/gpt-6.2-astra", effort: .high, options: options))
        XCTAssertNil(CodeModelSwitch.pending(after: [], model: "claude/claude-opus-5-5", effort: .high, options: options))
    }

    func testModelWithoutEffortsNamesNoEffortAndAnUnchangedLabelIsNoSwitch() {
        let messages = [
            user("u1"), reply("a1", "deepseek/deepseek-v4.1-flash-eco", .low),
            user("u2"), reply("a2", "deepseek/deepseek-v4.1-flash-eco", .high),
            user("u3"), reply("a3", "claude/claude-opus-5-5", .high),
        ]
        XCTAssertEqual(
            CodeModelSwitch.switches(in: messages, options: options),
            ["u3": CodeModelSwitch(from: "DeepSeek 4.1 Flash Eco", to: "Claude Opus 5.5 High", fromModel: "deepseek/deepseek-v4.1-flash-eco", toModel: "claude/claude-opus-5-5")]
        )
    }
}
