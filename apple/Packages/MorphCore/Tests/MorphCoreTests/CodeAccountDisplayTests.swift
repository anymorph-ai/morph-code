import Foundation
import XCTest
@testable import MorphCore

final class CodeAccountDisplayTests: XCTestCase {
    override func invokeTest() {
        MorphLocalization.withLanguage(.en) { super.invokeTest() }
    }

    private func account(
        _ id: String,
        provider: String = "claude",
        plan: String = "max_5x",
        measuredAt: String? = nil,
        reset5hAt: String? = nil,
        reset7dAt: String? = nil,
        healthy: Bool = true,
        cooldownUntil: String? = nil
    ) -> CodeAccountView {
        CodeAccountView(
            id: id,
            provider: provider,
            email: "\(id)@example.com",
            plan: plan,
            reset5hAt: reset5hAt,
            reset7dAt: reset7dAt,
            quotaUpdatedAt: measuredAt,
            healthy: healthy,
            cooldownUntil: cooldownUntil
        )
    }

    func testPlanLabelReadsTheWayProvidersNameTheirPlans() {
        let labels = ["max_5x", "max_20x", "MAX_20X", "max20x", "pro", "plus", "team", "ultra", "api", "  enterprise ", ""]
            .map { account("a", plan: $0).planLabel }

        XCTAssertEqual(labels, ["Max 5x", "Max 20x", "Max 20x", "Max 20x", "Pro", "Plus", "Team", "Ultra", "API", "Enterprise", ""])
    }

    func testCoolingDownFollowsHealthAndTheCooldownStamp() {
        XCTAssertFalse(account("a").isCoolingDown)
        XCTAssertFalse(account("a", cooldownUntil: "").isCoolingDown)
        XCTAssertTrue(account("a", cooldownUntil: "2026-12-04T17:00:00Z").isCoolingDown)
        XCTAssertTrue(account("a", healthy: false).isCoolingDown)
    }

    func testOnlyAPIBilledProvidersHaveNoUsageWindows() {
        XCTAssertTrue(account("a", provider: "claude").hasQuotaWindows)
        XCTAssertTrue(account("a", provider: "codex").hasQuotaWindows)
        XCTAssertFalse(account("a", provider: "deepseek").hasQuotaWindows)
        XCTAssertFalse(account("a", provider: "venice").hasQuotaWindows)
    }

    func testReadingMarksOnlyAccountsThatTrailThePool() throws {
        let newest = try XCTUnwrap(CodeDateParser.parse("2026-12-04T07:13:40Z"))
        let accounts = [
            account("same-check", measuredAt: "2026-12-04T07:13:02.123456789Z"),
            account("newest", measuredAt: "2026-12-04T07:13:40Z"),
            account("one-check-behind", measuredAt: "2026-12-04T07:08:41Z"),
            account("stale", provider: "codex", measuredAt: "2026-12-04T07:03:40Z"),
            account("never"),
            account("unreadable", measuredAt: "soon"),
            account("api", provider: "deepseek", plan: "api", measuredAt: "2026-12-04T09:00:00Z"),
        ]

        XCTAssertEqual(CodeQuotaReading.newest(in: accounts), newest)

        let readings = accounts.map { CodeQuotaReading.of($0, newest: newest) }
        XCTAssertEqual(readings, [
            .current,
            .current,
            .current,
            .stale(try XCTUnwrap(CodeDateParser.parse("2026-12-04T07:03:40Z"))),
            .missing,
            .missing,
            .notApplicable,
        ])
    }

    func testAPoolWithNoReadingMarksEveryAccountMissing() {
        let accounts = [account("a"), account("b", provider: "codex")]

        XCTAssertNil(CodeQuotaReading.newest(in: accounts))
        XCTAssertEqual(accounts.map { CodeQuotaReading.of($0, newest: nil) }, [.missing, .missing])
    }

    func testCompactResetCountdownFormatsRemainingTime() throws {
        let now = try XCTUnwrap(CodeDateParser.parse("2026-12-04T10:00:00Z"))

        XCTAssertNil(CodeAccountView.compactResetLabel(for: nil, now: now))
        XCTAssertNil(CodeAccountView.compactResetLabel(for: "", now: now))
        XCTAssertNil(CodeAccountView.compactResetLabel(for: "not-a-date", now: now))
        XCTAssertEqual(CodeAccountView.compactResetLabel(for: "2026-12-04T09:59:00Z", now: now), "Resetting soon")
        XCTAssertEqual(CodeAccountView.compactResetLabel(for: "2026-12-04T10:00:45Z", now: now), "Resetting soon")
        XCTAssertEqual(CodeAccountView.compactResetLabel(for: "2026-12-04T10:42:00Z", now: now), "42m")
        XCTAssertEqual(CodeAccountView.compactResetLabel(for: "2026-12-04T12:00:00Z", now: now), "2h")
        XCTAssertEqual(CodeAccountView.compactResetLabel(for: "2026-12-04T12:15:00Z", now: now), "2h 15m")
        XCTAssertEqual(CodeAccountView.compactResetLabel(for: "2026-12-07T10:00:00Z", now: now), "3d")
        XCTAssertEqual(CodeAccountView.compactResetLabel(for: "2026-12-07T14:30:00Z", now: now), "3d 4h")
    }
}
