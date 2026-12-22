import XCTest
@testable import MorphCore

final class CodeComposerDefaultsTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "ai.anymorph.morph.tests.composerDefaults.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func option(
        _ id: String,
        provider: String,
        efforts: [CodeReasoningEffort] = [.low, .medium, .high, .xhigh, .max]
    ) -> CodeModelOption {
        CodeModelOption(id: id, name: id, provider: provider, detail: "", available: true, efforts: efforts.map(\.rawValue))
    }

    func testLoadReturnsFallbackAutoWhenUnset() {
        let loaded = CodeComposerDefaults.load(from: defaults)
        XCTAssertEqual(loaded.defaultModel, "auto")
        XCTAssertTrue(loaded.effortByModel.isEmpty)
    }

    func testSaveAndLoadRoundTripsDefaultModelAndPerEngineEfforts() {
        var prefs = CodeComposerDefaults()
        XCTAssertTrue(prefs.rememberModel("claude/claude-opus-5-5"))
        XCTAssertFalse(prefs.rememberModel("claude/claude-opus-5-5"))
        XCTAssertFalse(prefs.rememberModel("   "))

        XCTAssertTrue(prefs.rememberEffort(.max, for: "claude/claude-opus-5-5"))
        XCTAssertTrue(prefs.rememberEffort(.high, for: "agy/gemini-4-neon-medium"))
        prefs.save(to: defaults)

        let reloaded = CodeComposerDefaults.load(from: defaults)
        XCTAssertEqual(reloaded.defaultModel, "claude/claude-opus-5-5")
        XCTAssertEqual(reloaded.effortByModel["claude/claude-opus-5-5"], .max)
        XCTAssertEqual(reloaded.effortByModel["agy/gemini-4-neon"], .high)
    }

    func testPreferredEffortRestoresPerModelFamilyAndNormalizesAgyTiersAndBareWireIds() {
        let options = [
            option("agy/gemini-4-neon-medium", provider: "antigravity", efforts: [.medium, .high, .xhigh]),
            option("claude/claude-opus-5-5", provider: "claude", efforts: [.low, .medium, .high, .xhigh, .max]),
            option("deepseek/deepseek-v4.1-flash-eco", provider: "deepseek", efforts: [.low, .high, .max]),
        ]

        var prefs = CodeComposerDefaults()
        prefs.rememberEffort(.xhigh, for: "agy/gemini-4-neon-high")
        prefs.rememberEffort(.max, for: "claude-opus-5-5")

        // Different agy tier suffix resolves to the same family preference
        XCTAssertEqual(prefs.preferredEffort(for: "agy/gemini-4-neon-medium", in: options), .xhigh)
        XCTAssertEqual(prefs.preferredEffort(for: "agy/gemini-4-neon", in: options), .xhigh)
        // Bare wire id and canonical id share the same preference
        XCTAssertEqual(prefs.preferredEffort(for: "claude/claude-opus-5-5", in: options), .max)
        // Unseen model falls back to .medium clamped to supported levels (.medium -> .high for deepseek)
        XCTAssertEqual(prefs.preferredEffort(for: "deepseek/deepseek-v4.1-flash-eco", in: options), .high)
    }

    func testPreferredEffortClampsSavedValueWhenModelLevelsChange() {
        let options = [
            option("agy/gemini-4-neon-medium", provider: "antigravity", efforts: [.medium, .high, .xhigh]),
        ]
        var prefs = CodeComposerDefaults()
        prefs.rememberEffort(.max, for: "agy/gemini-4-neon")

        // .max is not in [.medium, .high, .xhigh], so nearest clamps to .xhigh
        XCTAssertEqual(prefs.preferredEffort(for: "agy/gemini-4-neon-medium", in: options), .xhigh)
    }

    func testHydrationAdoptsRunningThreadWhenSelectionChangedWithoutPendingDraft() {
        XCTAssertTrue(
            CodeComposerDefaults.shouldAdoptThreadSettingsOnHydration(
                threadSelectionChanged: true,
                hasLiveRun: true,
                hasPendingSaveTask: false,
                hasPendingDraftModel: false
            )
        )
        // Keeps user's intentional mid-turn model pick on already-selected running thread
        XCTAssertFalse(
            CodeComposerDefaults.shouldAdoptThreadSettingsOnHydration(
                threadSelectionChanged: false,
                hasLiveRun: true,
                hasPendingSaveTask: false,
                hasPendingDraftModel: false
            )
        )
        // Keeps saved pendingModel draft when switching to a running thread
        XCTAssertFalse(
            CodeComposerDefaults.shouldAdoptThreadSettingsOnHydration(
                threadSelectionChanged: true,
                hasLiveRun: true,
                hasPendingSaveTask: false,
                hasPendingDraftModel: true
            )
        )
        // Always adopts idle thread unless a local save is in flight
        XCTAssertTrue(
            CodeComposerDefaults.shouldAdoptThreadSettingsOnHydration(
                threadSelectionChanged: false,
                hasLiveRun: false,
                hasPendingSaveTask: false,
                hasPendingDraftModel: false
            )
        )
        XCTAssertFalse(
            CodeComposerDefaults.shouldAdoptThreadSettingsOnHydration(
                threadSelectionChanged: true,
                hasLiveRun: false,
                hasPendingSaveTask: true,
                hasPendingDraftModel: false
            )
        )
    }

    func testCodableAndRemoteMergeSyncAcrossDevices() throws {
        let json = """
        {
          "defaultModel": "agy/gemini-4-neon-medium",
          "effortByModel": {
            "agy/gemini-4-neon-high": "high",
            "claude/claude-opus-5-5": "max",
            "invalid/model": "unsupported"
          }
        }
        """
        let remote = try JSONDecoder().decode(CodeComposerDefaults.self, from: Data(json.utf8))
        XCTAssertEqual(remote.defaultModel, "agy/gemini-4-neon-medium")
        XCTAssertEqual(remote.effortByModel["agy/gemini-4-neon"], .high)
        XCTAssertEqual(remote.effortByModel["claude/claude-opus-5-5"], .max)
        XCTAssertNil(remote.effortByModel["invalid/model"])

        // Fresh mobile device merges remote defaults cleanly
        var mobile = CodeComposerDefaults()
        XCTAssertTrue(mobile.merge(remote: remote, preferRemote: true))
        XCTAssertEqual(mobile.defaultModel, "agy/gemini-4-neon-medium")
        XCTAssertEqual(mobile.effortByModel["claude/claude-opus-5-5"], .max)
        XCTAssertFalse(mobile.merge(remote: remote, preferRemote: true))

        // When local has unsynced edits (preferRemote: false), local picks win while missing engines still backfill
        var mac = CodeComposerDefaults(
            defaultModel: "claude/claude-opus-5-5",
            effortByModel: ["claude/claude-opus-5-5": .medium]
        )
        XCTAssertTrue(mac.merge(remote: remote, preferRemote: false))
        XCTAssertEqual(mac.defaultModel, "claude/claude-opus-5-5")
        XCTAssertEqual(mac.effortByModel["claude/claude-opus-5-5"], .medium)
        XCTAssertEqual(mac.effortByModel["agy/gemini-4-neon"], .high)
    }
}
