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
        {"memberId":"aaron","projects":[],"threads":[{"id":"t1","projectId":"p1","memberId":"aaron","title":"아침 브리핑","model":"agy/gemini-4-neon-high","provider":"agy","executionTarget":"cloud","status":"idle","scheduleId":"sch-1","unreadCount":1,"createdAt":"a","updatedAt":"b"}],
         "approvals":[],"artifacts":[],"plugins":[],"accounts":[],
         "schedules":[{"id":"sch-1","memberId":"aaron","title":"아침 브리핑","prompt":"정리","projectId":"p1","rrule":"FREQ=DAILY;BYHOUR=9;BYMINUTE=0","timezone":"Asia/Seoul","model":"agy/gemini-4-neon-high","enabled":true,"nextRunAt":"2026-11-30T00:00:00Z","runs":[{"id":"r1","threadId":"t1","trigger":"manual","status":"started","startedAt":"2026-11-29T00:00:00Z"}],"createdBy":"member","createdAt":"a","updatedAt":"b"}]}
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

    func testEffectiveReviewOnRunAndOneShotDecoding() throws {
        let json = """
        {"id":"sch-w1","memberId":"aaron","title":"PR 체크","prompt":"CI 확인","projectId":"p1","threadId":"t1","rrule":"","runAt":"2026-12-10T09:00:00Z","oneShot":true,"timezone":"Asia/Seoul","model":"agy/gemini-4-neon-high","enabled":true,"purpose":"snooze_wakeup","nextRunAt":"2026-12-10T09:00:00Z","runs":[],"createdAt":"a","updatedAt":"b"}
        """
        let wakeup = try JSONDecoder().decode(CodeSchedule.self, from: Data(json.utf8))
        XCTAssertTrue(wakeup.isOneShot)
        XCTAssertTrue(wakeup.isSnoozeWakeup)
        XCTAssertTrue(wakeup.effectiveReviewOnRun)
        XCTAssertEqual(CodeScheduleCadence(schedule: wakeup).kind, .once)

        let fastLoop = CodeSchedule(id: "s2", memberId: "aaron", title: "loop", prompt: "p", projectId: "p1", rrule: "FREQ=MINUTELY;INTERVAL=5", createdAt: "a", updatedAt: "b")
        XCTAssertFalse(fastLoop.effectiveReviewOnRun)
        let fastLoopExplicit = CodeSchedule(id: "s3", memberId: "aaron", title: "loop", prompt: "p", projectId: "p1", rrule: "FREQ=MINUTELY;INTERVAL=5", reviewOnRun: true, createdAt: "a", updatedAt: "b")
        XCTAssertTrue(fastLoopExplicit.effectiveReviewOnRun)
        let daily = CodeSchedule(id: "s4", memberId: "aaron", title: "daily", prompt: "p", projectId: "p1", rrule: "FREQ=DAILY;BYHOUR=9", createdAt: "a", updatedAt: "b")
        XCTAssertTrue(daily.effectiveReviewOnRun)
    }

    func testScheduleLinkedSnoozeAndReviewFields() throws {
        let json = """
        {"id":"t1","projectId":"p1","memberId":"aaron","title":"Deploy","model":"m","provider":"agy","executionTarget":"cloud","status":"idle","unreadCount":1,"snoozedUntil":"2020-01-01T00:00:00Z","snoozedScheduleId":"sch-1","createdAt":"a","updatedAt":"b"}
        """
        let linked = try JSONDecoder().decode(CodeThread.self, from: Data(json.utf8))
        // Schedule-linked snooze remains snoozed even after snoozedUntil passes while schedule is active.
        XCTAssertTrue(linked.isScheduleSnoozed)
        XCTAssertTrue(linked.isSnoozed(now: Date(), activeScheduleIds: ["sch-1"]))
        XCTAssertFalse(linked.isSnoozed(now: Date(), activeScheduleIds: []))
        XCTAssertFalse(linked.isNeedsReview)

        let reviewJson = """
        {"id":"t2","projectId":"p1","memberId":"aaron","title":"Briefing","model":"m","provider":"agy","executionTarget":"cloud","status":"idle","unreadCount":1,"reviewRequestedAt":"2026-12-09T09:00:00Z","reviewReason":"scheduled_run","reviewScheduleId":"sch-9","reviewRunId":"srun-1","createdAt":"a","updatedAt":"b"}
        """
        let review = try JSONDecoder().decode(CodeThread.self, from: Data(reviewJson.utf8))
        XCTAssertTrue(review.isNeedsReview)
        XCTAssertEqual(review.parsedReviewReason, .scheduledRun)
        XCTAssertEqual(review.reviewScheduleId, "sch-9")
        XCTAssertEqual(review.reviewRunId, "srun-1")

        let noticeJson = #"{"kind":"snooze_wakeup","host":"mac","threadId":"t1","title":"Deploy","body":"Time to revisit"}"#
        let notice = try JSONDecoder().decode(MorphCodeNotice.self, from: Data(noticeJson.utf8))
        XCTAssertEqual(notice.kind, .snoozeWakeup)
    }

    func testScheduledListVisibilityAndPureTimeSnoozeBoundary() throws {
        let activeWakeup = CodeSchedule(
            id: "w1", memberId: "aaron", title: "Check CI", prompt: "Check", projectId: "p1", threadId: "t1",
            rrule: "", runAt: "2099-01-01T00:00:00Z", oneShot: true, enabled: true,
            purpose: CodeSchedulePurpose.snoozeWakeup, nextRunAt: "2099-01-01T00:00:00Z",
            createdAt: "a", updatedAt: "b"
        )
        let disabledWakeup = CodeSchedule(
            id: "w2", memberId: "aaron", title: "Done CI", prompt: "Check", projectId: "p1", threadId: "t1",
            rrule: "", runAt: "2026-01-01T00:00:00Z", oneShot: true, enabled: false,
            purpose: CodeSchedulePurpose.snoozeWakeup, nextRunAt: nil,
            createdAt: "a", updatedAt: "b"
        )
        let noNextRunWakeup = CodeSchedule(
            id: "w3", memberId: "aaron", title: "Spent CI", prompt: "Check", projectId: "p1", threadId: "t1",
            rrule: "", runAt: "2026-01-01T00:00:00Z", oneShot: true, enabled: true,
            purpose: CodeSchedulePurpose.snoozeWakeup, nextRunAt: "",
            createdAt: "a", updatedAt: "b"
        )
        let pausedRoutine = CodeSchedule(
            id: "r1", memberId: "aaron", title: "Daily", prompt: "Check", projectId: "p1",
            rrule: "FREQ=DAILY;BYHOUR=9", enabled: false, createdAt: "a", updatedAt: "b"
        )
        XCTAssertTrue(activeWakeup.isVisibleInScheduledList)
        XCTAssertFalse(disabledWakeup.isVisibleInScheduledList)
        XCTAssertFalse(noNextRunWakeup.isVisibleInScheduledList)
        XCTAssertTrue(pausedRoutine.isVisibleInScheduledList)

        let now = Date()
        let pureFutureJson = """
        {"id":"t-pure","projectId":"p1","memberId":"aaron","title":"Later","model":"m","provider":"agy","executionTarget":"cloud","status":"idle","unreadCount":0,"snoozedUntil":"2099-01-01T00:00:00Z","createdAt":"a","updatedAt":"b"}
        """
        let pureExpiredJson = """
        {"id":"t-exp","projectId":"p1","memberId":"aaron","title":"Now","model":"m","provider":"agy","executionTarget":"cloud","status":"idle","unreadCount":0,"snoozedUntil":"2020-01-01T00:00:00Z","createdAt":"a","updatedAt":"b"}
        """
        let linkedJson = """
        {"id":"t-linked","projectId":"p1","memberId":"aaron","title":"Scheduled","model":"m","provider":"agy","executionTarget":"cloud","status":"idle","unreadCount":0,"snoozedUntil":"2099-01-01T00:00:00Z","snoozedScheduleId":"w1","createdAt":"a","updatedAt":"b"}
        """
        let pureFuture = try JSONDecoder().decode(CodeThread.self, from: Data(pureFutureJson.utf8))
        let pureExpired = try JSONDecoder().decode(CodeThread.self, from: Data(pureExpiredJson.utf8))
        let linked = try JSONDecoder().decode(CodeThread.self, from: Data(linkedJson.utf8))

        XCTAssertTrue(pureFuture.isPureTimeSnoozed(now: now, activeScheduleIds: ["w1"]))
        XCTAssertFalse(pureExpired.isPureTimeSnoozed(now: now, activeScheduleIds: ["w1"]))
        XCTAssertTrue(linked.isSnoozed(now: now, activeScheduleIds: ["w1"]))
        XCTAssertFalse(linked.isPureTimeSnoozed(now: now, activeScheduleIds: ["w1"]))
        XCTAssertFalse(linked.isPureTimeSnoozed(now: now, activeScheduleIds: []))
    }
}

private extension CodeScheduleCadence {
    func with(customRule: String) -> CodeScheduleCadence {
        var copy = self
        copy.customRule = customRule
        return copy
    }
}
