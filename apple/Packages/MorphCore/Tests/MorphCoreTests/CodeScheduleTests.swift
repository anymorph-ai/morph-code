import XCTest
@testable import MorphCore

final class CodeScheduleTests: XCTestCase {
    override func invokeTest() {
        MorphLocalization.withLanguage(.ko) { super.invokeTest() }
    }

    func testLabelsWordRulesLikeTheServer() {
        XCTAssertEqual(CodeScheduleCadence.label(for: "FREQ=DAILY;BYHOUR=9;BYMINUTE=0"), "매일 09:00")
        XCTAssertEqual(CodeScheduleCadence.label(for: "RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;BYHOUR=9;BYMINUTE=30"), "평일 09:30")
        XCTAssertEqual(CodeScheduleCadence.label(for: "FREQ=WEEKLY;INTERVAL=2;BYDAY=WE;BYHOUR=10"), "2주마다 수 10:00")
        XCTAssertEqual(CodeScheduleCadence.label(for: "FREQ=MONTHLY;BYMONTHDAY=1;BYHOUR=18;BYMINUTE=0"), "매월 1일 18:00")
        XCTAssertEqual(CodeScheduleCadence.label(for: "FREQ=MINUTELY;INTERVAL=30"), "30분마다")
        XCTAssertEqual(CodeScheduleCadence.label(for: "FREQ=HOURLY;BYMINUTE=15", timezone: "America/New_York"), "매시간 15분 (America/New_York)")
        XCTAssertEqual(CodeScheduleCadence.label(for: "FREQ=YEARLY"), "FREQ=YEARLY")
    }

    func testShortLabelsSayHowOftenInAWordForTheList() {
        XCTAssertEqual(CodeScheduleCadence.shortLabel(for: "FREQ=DAILY;BYHOUR=9;BYMINUTE=0"), "매일")
        XCTAssertEqual(CodeScheduleCadence.shortLabel(for: "RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;BYHOUR=9;BYMINUTE=30"), "평일")
        XCTAssertEqual(CodeScheduleCadence.shortLabel(for: "FREQ=WEEKLY;BYDAY=FR;BYHOUR=18;BYMINUTE=0"), "매주")
        XCTAssertEqual(CodeScheduleCadence.shortLabel(for: "FREQ=MONTHLY;BYMONTHDAY=1;BYHOUR=18;BYMINUTE=0"), "매월")
        XCTAssertEqual(CodeScheduleCadence.shortLabel(for: "FREQ=HOURLY;BYMINUTE=15"), "매시간")
        XCTAssertEqual(CodeScheduleCadence.shortLabel(for: "FREQ=MINUTELY;INTERVAL=30"), "30분마다")
        XCTAssertEqual(CodeScheduleCadence.shortLabel(for: "FREQ=DAILY;INTERVAL=2;BYHOUR=7,19"), "직접 정한 주기")
    }

    func testPresetsRoundTripThroughTheirRules() {
        let cases: [(CodeScheduleCadence, String)] = [
            (CodeScheduleCadence(kind: .everyMinutes, minuteInterval: 15), "FREQ=MINUTELY;INTERVAL=15"),
            (CodeScheduleCadence(kind: .hourly, minute: 5), "FREQ=HOURLY;BYMINUTE=5"),
            (CodeScheduleCadence(kind: .daily, hour: 8, minute: 30), "FREQ=DAILY;BYHOUR=8;BYMINUTE=30"),
            (CodeScheduleCadence(kind: .weekdays, hour: 9), "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;BYHOUR=9;BYMINUTE=0"),
            (CodeScheduleCadence(kind: .weekly, hour: 17, weekdays: [5, 1]), "FREQ=WEEKLY;BYDAY=MO,FR;BYHOUR=17;BYMINUTE=0"),
            (CodeScheduleCadence(kind: .monthly, hour: 18, monthDay: 25), "FREQ=MONTHLY;BYMONTHDAY=25;BYHOUR=18;BYMINUTE=0"),
        ]
        for (cadence, rule) in cases {
            XCTAssertEqual(cadence.rrule, rule)
            XCTAssertEqual(CodeScheduleCadence(rrule: rule), cadence.with(customRule: rule), rule)
        }
    }

    func testRulesOutsideThePresetsStayCustom() {
        let cadence = CodeScheduleCadence(rrule: "RRULE:FREQ=DAILY;INTERVAL=2;BYHOUR=7,19")
        XCTAssertEqual(cadence.kind, .custom)
        XCTAssertEqual(cadence.rrule, "FREQ=DAILY;INTERVAL=2;BYHOUR=7,19")
        XCTAssertEqual(CodeScheduleCadence(kind: .everyMinutes, minuteInterval: 0).rrule, "FREQ=MINUTELY;INTERVAL=1")
        XCTAssertEqual(CodeScheduleCadence(kind: .everyMinutes, minuteInterval: 1).rrule, "FREQ=MINUTELY;INTERVAL=1")
        XCTAssertEqual(CodeScheduleCadence(kind: .weekly, weekdays: []).rrule, "FREQ=WEEKLY;BYDAY=MO;BYHOUR=9;BYMINUTE=0")
    }

    func testSnapshotDecodesSchedulesAndOlderServers() throws {
        let json = """
        {"memberId":"local","projects":[],"threads":[{"id":"t1","projectId":"p1","memberId":"local","title":"Morning briefing","model":"claude/claude-sonnet-5-5","provider":"claude","executionTarget":"local","status":"idle","scheduleId":"sch-1","unreadCount":1,"createdAt":"a","updatedAt":"b"}],
         "approvals":[],"artifacts":[],"plugins":[],"accounts":[],
         "schedules":[{"id":"sch-1","memberId":"local","title":"Morning briefing","prompt":"Summarize","projectId":"p1","rrule":"FREQ=DAILY;BYHOUR=9;BYMINUTE=0","timezone":"UTC","model":"claude/claude-sonnet-5-5","enabled":true,"nextRunAt":"2026-11-30T00:00:00Z","runs":[{"id":"r1","threadId":"t1","trigger":"manual","status":"started","startedAt":"2026-11-29T00:00:00Z"}],"createdBy":"local","createdAt":"a","updatedAt":"b"}]}
        """
        let snapshot = try JSONDecoder().decode(MorphCodeStateSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(snapshot.threads.first?.scheduleId, "sch-1")
        XCTAssertEqual(snapshot.schedules?.first?.runs.first?.threadId, "t1")
        XCTAssertNil(snapshot.schedules?.first?.reasoningEffort)

        let older = #"{"memberId":"aaron","projects":[],"threads":[],"approvals":[],"artifacts":[],"plugins":[],"accounts":[]}"#
        let old = try JSONDecoder().decode(MorphCodeStateSnapshot.self, from: Data(older.utf8))
        XCTAssertNil(old.schedules)
    }

    func testInputsLeaveOutWhatDoesNotChange() throws {
        let data = try JSONEncoder().encode(CodeScheduleInput(prompt: "점검", enabled: false))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["prompt", "enabled"])
    }
}

private extension CodeScheduleCadence {
    func with(customRule: String) -> CodeScheduleCadence {
        var copy = self
        copy.customRule = customRule
        return copy
    }
}
