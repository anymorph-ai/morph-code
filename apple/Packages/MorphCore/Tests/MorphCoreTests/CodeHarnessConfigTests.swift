import XCTest
@testable import MorphCore

final class CodeHarnessConfigTests: XCTestCase {
    func testDecodesTheAutoCompactTokenLimit() throws {
        let json = #"{"agentsMd":"","mcpServers":[],"autoCompactEnabled":true,"autoCompactTokens":400000}"#
        let config = try JSONDecoder().decode(CodeHarnessConfig.self, from: Data(json.utf8))
        XCTAssertEqual(config.autoCompactTokens, 400_000)
        XCTAssertEqual(config.effectiveAutoCompactTokens, 400_000)
    }

    func testFallsBackToTheServerDefault() {
        XCTAssertEqual(CodeHarnessConfig().effectiveAutoCompactTokens, 500_000)
    }

    func testLabelsTokenLimits() {
        XCTAssertEqual(CodeHarnessConfig.tokenLimitLabel(500_000), "500k")
        XCTAssertEqual(CodeHarnessConfig.tokenLimitLabel(200_000), "200k")
        XCTAssertEqual(CodeHarnessConfig.tokenLimitLabel(1_000_000), "1M")
    }

    func testAgyHarnessModeAlwaysResolvesToNative() {
        let cfg = CodeHarnessConfig(providerHarnesses: ["claude": "morphcode", "codex": "native", "agy": "morphcode"])
        XCTAssertEqual(cfg.harnessMode(for: "agy"), .native)
        XCTAssertEqual(cfg.harnessMode(for: "AGY"), .native)
        XCTAssertEqual(cfg.harnessMode(for: "claude"), .morphcode)
        XCTAssertEqual(cfg.harnessMode(for: "codex"), .native)
    }
}
