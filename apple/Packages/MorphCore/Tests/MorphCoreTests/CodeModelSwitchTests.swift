import XCTest
@testable import MorphCore

final class CodeModelSwitchTests: XCTestCase {
    override func invokeTest() {
        MorphLocalization.withLanguage(.en) { super.invokeTest() }
    }

    private let options: [CodeModelOption] = [
        CodeModelOption(id: "agy/gemini-4-neon-high", name: "Gemini 4 Neon High", provider: "antigravity", detail: "", efforts: ["medium", "high"]),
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
            user("u1"), reply("a1", "agy/gemini-4-neon-high", .high),
            user("u2"), reply("a2", "claude/claude-opus-5-5", .high),
        ]
        let switches = CodeModelSwitch.switches(in: messages, options: options)
        XCTAssertEqual(switches, ["u2": CodeModelSwitch(from: "Gemini 4 Neon High", to: "Claude Opus 5.5 High", fromModel: "agy/gemini-4-neon-high", toModel: "claude/claude-opus-5-5")])
        XCTAssertEqual(switches["u2"]?.label, "Gemini 4 Neon High → Claude Opus 5.5 High")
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

    func testSameSettingAndAgyTierInTheIdAreNotSwitches() {
        let messages = [
            user("u1"), reply("a1", "agy/gemini-4-neon-high", .high),
            user("u2"), reply("a2", "agy/gemini-4-neon-medium", .high),
            user("u3"), reply("a3", "agy/gemini-4-neon-high", .high),
        ]
        XCTAssertTrue(CodeModelSwitch.switches(in: messages, options: options).isEmpty)
    }

    func testFirstTurnAndSystemNotesDoNotMakeSwitches() {
        let messages = [
            user("u1"), reply("a1", "claude/claude-opus-5-5", .high),
            CodeMessage(id: "s1", threadId: "t", role: "system", content: "대화 컨텍스트를 압축했습니다.", createdAt: ""),
            user("u2"), reply("a2", "claude/claude-opus-5-5", .high),
        ]
        XCTAssertTrue(CodeModelSwitch.switches(in: messages, options: options).isEmpty)
    }

    func testRequestsSentIntoATurnKeepTheSwitchOnTheFirstRequest() {
        let messages = [
            user("u1"), reply("a1", "agy/gemini-4-neon-high", .high),
            user("u2"), user("u3"), reply("a2", "claude/claude-opus-5-5", .high),
        ]
        XCTAssertEqual(Array(CodeModelSwitch.switches(in: messages, options: options).keys), ["u2"])
    }

    func testARunningTurnSwitchesFromItsStoredRequest() {
        let messages = [
            user("u1"), reply("a1", "agy/gemini-4-neon-high", .high),
            user("u2", model: "claude/claude-opus-5-5", effort: .high),
        ]
        XCTAssertEqual(
            CodeModelSwitch.switches(in: messages, options: options)["u2"],
            CodeModelSwitch(from: "Gemini 4 Neon High", to: "Claude Opus 5.5 High", fromModel: "agy/gemini-4-neon-high", toModel: "claude/claude-opus-5-5")
        )
    }

    func testARunningTurnFromAnOlderServerComparesTheModelOnly() {
        let sameModel = [user("u1"), reply("a1", "claude/claude-opus-5-5", .high), user("u2", model: "claude/claude-opus-5-5")]
        XCTAssertTrue(CodeModelSwitch.switches(in: sameModel, options: options).isEmpty)

        let newModel = [user("u1"), reply("a1", "agy/gemini-4-neon-high", .high), user("u2", model: "claude/claude-opus-5-5")]
        XCTAssertEqual(
            CodeModelSwitch.switches(in: newModel, options: options)["u2"],
            CodeModelSwitch(from: "Gemini 4 Neon High", to: "Claude Opus 5.5", fromModel: "agy/gemini-4-neon-high", toModel: "claude/claude-opus-5-5")
        )
    }

    func testPendingRequestSwitchesFromTheLastReply() {
        let messages = [user("u1"), reply("a1", "agy/gemini-4-neon-high", .high)]
        XCTAssertEqual(
            CodeModelSwitch.pending(after: messages, model: "claude/claude-opus-5-5", effort: .high, options: options),
            CodeModelSwitch(from: "Gemini 4 Neon High", to: "Claude Opus 5.5 High", fromModel: "agy/gemini-4-neon-high", toModel: "claude/claude-opus-5-5")
        )
        XCTAssertNil(CodeModelSwitch.pending(after: messages, model: "agy/gemini-4-neon-medium", effort: .high, options: options))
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
            ["u3": CodeModelSwitch(from: "DeepSeek Eco", to: "Claude Opus 5.5 High", fromModel: "deepseek/deepseek-v4.1-flash-eco", toModel: "claude/claude-opus-5-5")]
        )
    }

    func testReplyStoredWithTheBareWireIdIsTheSameModelAsItsRequest() {
        // A native turn records the model the API reported, claude-opus-5-5, while its request keeps the menu id.
        let messages = [
            user("u1", model: "claude/claude-opus-5-5", effort: .high), reply("a1", "claude-opus-5-5", .high),
            user("u2", model: "claude/claude-opus-5-5", effort: .high), reply("a2", "claude/claude-opus-5-5", .high),
            user("u3", model: "claude/claude-opus-5-5", effort: .high),
        ]
        XCTAssertTrue(CodeModelSwitch.switches(in: messages, options: options).isEmpty)
        XCTAssertNil(CodeModelSwitch.pending(after: messages, model: "claude/claude-opus-5-5", effort: .high, options: options))
    }

    func testBareWireIdIsNamedAndLinkedAsTheListedModel() {
        let messages = [user("u1"), reply("a1", "gemini-4-neon", .high), user("u2"), reply("a2", "claude-opus-5-5", .high)]
        XCTAssertEqual(
            CodeModelSwitch.switches(in: messages, options: options)["u2"],
            CodeModelSwitch(from: "Gemini 4 Neon High", to: "Claude Opus 5.5 High", fromModel: "agy/gemini-4-neon", toModel: "claude/claude-opus-5-5")
        )
    }

    func testMidTurnBlockBuildsSwitchDividerAndTimelineHandlesModelSwitchEvent() throws {
        let json = #"{"type":"model_switch","threadId":"t1","block":{"id":"blk-msw-1","kind":"model_switch","status":"ok","modelSwitch":{"fromModel":"deepseek/deepseek-v4.1-flash-eco","toModel":"agy/gemini-4-neon-medium","fromEffort":"high","toEffort":"high"}}}"#
        let event = try JSONDecoder().decode(CodeStreamEvent.self, from: Data(json.utf8))
        var timeline = CodeLiveTimeline()
        timeline.apply(event)

        XCTAssertEqual(timeline.entries.count, 1)
        XCTAssertEqual(timeline.entries.first?.kind, "model_switch")
        let change = try XCTUnwrap(CodeModelSwitch.fromBlock(timeline.entries.first?.modelSwitch, options: options))
        XCTAssertEqual(change.from, "DeepSeek Eco")
        XCTAssertEqual(change.to, "Gemini 4 Neon High")

        let items = CodeTurnSummary.workItems(timeline.entries)
        XCTAssertEqual(items.count, 1)
        guard case .modelSwitch(let block) = items[0] else {
            return XCTFail("expected .modelSwitch work item")
        }
        XCTAssertEqual(block.id, "blk-msw-1")

        let gate = CodeLivePublishGate(minInterval: 1.0)
        XCTAssertTrue(gate.shouldPublishImmediately(eventType: "model_switch", previousEntryCount: 1, newEntryCount: 1, now: Date()))
    }

    func testDiffersHelperDetectsModelAndEffortChangesAndIgnoresAgyTierDedup() {
        XCTAssertTrue(CodeModelSwitch.differs(
            activeModel: "deepseek/deepseek-v4.1-flash-eco",
            activeEffort: .high,
            selectedModel: "agy/gemini-4-neon-medium",
            selectedEffort: .high,
            options: options
        ))
        XCTAssertFalse(CodeModelSwitch.differs(
            activeModel: "agy/gemini-4-neon-high",
            activeEffort: .high,
            selectedModel: "agy/gemini-4-neon-medium",
            selectedEffort: .high,
            options: options
        ))
        XCTAssertTrue(CodeModelSwitch.differs(
            activeModel: "agy/gemini-4-neon-high",
            activeEffort: .medium,
            selectedModel: "agy/gemini-4-neon-medium",
            selectedEffort: .high,
            options: options
        ))
    }

    func testComposerDraftPreservesPendingModelSwitchWhenTextIsEmpty() {
        let draft = CodeComposerDraft(pendingModel: "agy/gemini-4-neon-medium", pendingEffort: .high)
        XCTAssertFalse(draft.isEmpty)
        XCTAssertTrue(CodeComposerDraft().isEmpty)
    }

    func testQueuedPromptDecodesOptionalModel() throws {
        let json = """
        {
          "id": "q-1",
          "prompt": "follow up",
          "model": "agy/gemini-4-neon-medium",
          "createdAt": "2026-12-10T00:00:00Z"
        }
        """
        let decoded = try JSONDecoder().decode(CodeQueuedPrompt.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.model, "agy/gemini-4-neon-medium")
        XCTAssertEqual(decoded.prompt, "follow up")
    }
}
