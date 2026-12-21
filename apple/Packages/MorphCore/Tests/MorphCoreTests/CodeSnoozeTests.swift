import XCTest
@testable import MorphCore

final class CodeSnoozeTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Seoul")!
        return calendar
    }()
    private let en = Locale(identifier: "en_US")
    private let ko = Locale(identifier: "ko_KR")

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0, second: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    private func presets(at now: Date, locale: Locale? = nil) -> [CodeSnoozePreset] {
        CodeSnooze.presets(now: now, calendar: calendar, locale: locale ?? en)
    }

    func testDefaultMenuOnAWeekdayAfternoon() {
        MorphLocalization.withLanguage(.en) {
            // Wednesday, 2 PM.
            let rows = presets(at: date(2026, 12, 9, 14))
            XCTAssertEqual(rows.map(\.label), ["In 1 hour", "In 3 hours", "This evening", "Tomorrow", "Next week", "Indefinitely"])
            XCTAssertEqual(rows.map(\.detail), ["3:00 PM", "5:00 PM", "6:00 PM", "9:00 AM", "Mon 9:00 AM", "∞"])
            XCTAssertEqual(rows.map(\.until).dropLast(), [
                date(2026, 12, 9, 15), date(2026, 12, 9, 17), date(2026, 12, 9, 18), date(2026, 12, 10, 9), date(2026, 12, 14, 9),
            ])
            XCTAssertEqual(rows.map(\.id), ["after:60", "after:180", "at:today:18:00", "at:tomorrow:09:00", "at:weekday2:09:00", "indefinite"])
            XCTAssertEqual(rows.map(\.isIndefinite), [false, false, false, false, false, true])
        }
    }

    func testKoreanLabels() {
        MorphLocalization.withLanguage(.ko) {
            let rows = presets(at: date(2026, 12, 9, 14), locale: ko)
            XCTAssertEqual(rows.map(\.label), ["1시간 후", "3시간 후", "오늘 저녁", "내일", "다음 주", "무기한"])
            XCTAssertEqual(rows.map(\.detail), ["오후 3:00", "오후 5:00", "오후 6:00", "오전 9:00", "월 오전 9:00", "∞"])
        }
    }

    func testAClockTimeThatHasPassedIsLeftOut() {
        MorphLocalization.withLanguage(.en) {
            // Wednesday, 7 PM: this evening's 6 PM is gone.
            let rows = presets(at: date(2026, 12, 9, 19))
            XCTAssertEqual(rows.map(\.label), ["In 1 hour", "In 3 hours", "Tomorrow", "Next week", "Indefinitely"])
            // Exactly 6 PM is not ahead of now either.
            XCTAssertFalse(presets(at: date(2026, 12, 9, 18)).contains { $0.id == "at:today:18:00" })
        }
    }

    func testOneRowPerWakeMinuteKeepsTheEarlierSetting() {
        MorphLocalization.withLanguage(.en) {
            // 5 PM: "In 1 hour" and "This evening" both wake at 6 PM.
            let rows = presets(at: date(2026, 12, 9, 17))
            XCTAssertEqual(rows.map(\.label), ["In 1 hour", "In 3 hours", "Tomorrow", "Next week", "Indefinitely"])
            XCTAssertEqual(rows.first?.until, date(2026, 12, 9, 18))

            // Sunday: next Monday morning is tomorrow morning, so the two fold into one "Tomorrow" row.
            let sunday = presets(at: date(2026, 12, 13, 10))
            XCTAssertEqual(sunday.map(\.label), ["In 1 hour", "In 3 hours", "This evening", "Tomorrow", "Indefinitely"])
            XCTAssertEqual(sunday[3].until, date(2026, 12, 14, 9))
        }
    }

    func testRowsAreSortedSoonestFirst() {
        MorphLocalization.withLanguage(.en) {
            // 4:30 PM: 3 hours from now (7:30 PM) lands after this evening (6 PM).
            let rows = presets(at: date(2026, 12, 9, 16, 30))
            XCTAssertEqual(rows.map(\.label), ["In 1 hour", "This evening", "In 3 hours", "Tomorrow", "Next week", "Indefinitely"])
            let wakes = rows.dropLast().map(\.until)
            XCTAssertEqual(wakes, wakes.sorted())
        }
    }

    func testADurationThatCrossesMidnightShowsItsDay() {
        MorphLocalization.withLanguage(.en) {
            // Wednesday, 11:30 PM.
            let rows = presets(at: date(2026, 12, 9, 23, 30))
            XCTAssertEqual(rows.map(\.label), ["In 1 hour", "In 3 hours", "Tomorrow", "Next week", "Indefinitely"])
            XCTAssertEqual(rows.map(\.detail), ["Thu 12:30 AM", "Thu 2:30 AM", "9:00 AM", "Mon 9:00 AM", "∞"])
        }
    }

    func testNextWeekOnAMondayIsAWeekAhead() {
        MorphLocalization.withLanguage(.en) {
            // Monday, 8 AM: next week is the Monday after, never today.
            let rows = presets(at: date(2026, 12, 14, 8))
            let nextWeek = rows.first { $0.id == "at:weekday2:09:00" }
            XCTAssertEqual(nextWeek?.label, "Next week")
            XCTAssertEqual(nextWeek?.until, date(2026, 12, 21, 9))
        }
    }

    func testOtherDurationsAndWeekdays() {
        MorphLocalization.withLanguage(.en) {
            let now = date(2026, 12, 9, 14)
            let rows = CodeSnooze.presets(
                now: now,
                calendar: calendar,
                locale: en,
                settings: [
                    .after(minutes: 30), .after(minutes: 1), .after(minutes: 2880), .after(minutes: 1440),
                    .at(day: .today, hour: 15, minute: 30), .at(day: .weekday(6), hour: 10, minute: 0),
                ],
                includesIndefinite: false
            )
            XCTAssertEqual(rows.map(\.label), ["In 1 minute", "In 30 minutes", "This afternoon", "In 1 day", "Friday", "In 2 days"])
            XCTAssertEqual(rows.map(\.detail), ["2:01 PM", "2:30 PM", "3:30 PM", "Thu 2:00 PM", "10:00 AM", "Fri 2:00 PM"])
        }
    }

    func testCalendarDaysSurviveADaylightSavingChange() {
        MorphLocalization.withLanguage(.en) {
            var newYork = Calendar(identifier: .gregorian)
            newYork.timeZone = TimeZone(identifier: "America/New_York")!
            // Saturday before clocks spring forward on 8 March 2026: tomorrow is a 23-hour day.
            let now = newYork.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 23, minute: 30))!
            let tomorrow = CodeSnooze.resolve(.at(day: .tomorrow, hour: 9, minute: 0), now: now, calendar: newYork, locale: en)
            XCTAssertEqual(tomorrow?.until, newYork.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 9)))
        }
    }

    func testIndefiniteWake() throws {
        XCTAssertTrue(CodeSnooze.isIndefinite(iso: CodeSnooze.indefiniteUntilISO))
        XCTAssertTrue(CodeSnooze.isIndefinite(iso: "9999-12-31T23:59:59.000Z"))
        XCTAssertFalse(CodeSnooze.isIndefinite(iso: "2099-01-01T00:00:00Z"))
        XCTAssertFalse(CodeSnooze.isIndefinite(iso: nil))
        XCTAssertFalse(CodeSnooze.isIndefinite(iso: " "))

        let rows = presets(at: date(2026, 12, 9, 14))
        XCTAssertEqual(rows.last?.untilISO, "9999-12-31T23:59:59Z")
        XCTAssertEqual(rows.first?.untilISO, "2026-12-09T06:00:00Z")

        func thread(_ fields: String) throws -> CodeThread {
            let json = """
            {"id":"t1","projectId":"p1","memberId":"aaron","title":"Later","model":"m","provider":"agy","executionTarget":"cloud","status":"idle","unreadCount":0,\(fields)"createdAt":"a","updatedAt":"b"}
            """
            return try JSONDecoder().decode(CodeThread.self, from: Data(json.utf8))
        }
        let forever = try thread(#""snoozedUntil":"9999-12-31T23:59:59Z","#)
        XCTAssertTrue(forever.isIndefinitelySnoozed)
        XCTAssertTrue(forever.isSnoozed(now: Date(), activeScheduleIds: []))
        XCTAssertFalse(try thread(#""snoozedUntil":"2099-01-01T00:00:00Z","#).isIndefinitelySnoozed)
        XCTAssertFalse(try thread("").isIndefinitelySnoozed)
        // A thread waiting on a schedule is not indefinite, whatever its wake time says.
        XCTAssertFalse(try thread(#""snoozedUntil":"9999-12-31T23:59:59Z","snoozedScheduleId":"sch-1","#).isIndefinitelySnoozed)

        let interrupted = try thread(#""reviewRequestedAt":"2026-12-09T09:00:00Z","reviewReason":"snooze_interrupted","#)
        XCTAssertEqual(interrupted.parsedReviewReason, .snoozeInterrupted)
    }

    func testWakeCountdown() {
        let now = date(2026, 12, 9, 14, 0, second: 50)
        MorphLocalization.withLanguage(.en) {
            XCTAssertEqual(CodeSnooze.wakeLabel(iso: CodeSnooze.indefiniteUntilISO, now: now), "∞")
            XCTAssertEqual(CodeSnooze.wakeLabel(until: date(2026, 12, 9, 13), now: now), "now")
            XCTAssertEqual(CodeSnooze.wakeLabel(until: nil, now: now), "now")
            XCTAssertEqual(CodeSnooze.wakeLabel(iso: "", now: now), "now")
            // Clock minutes: 14:00:50 to 14:01:10 is one minute.
            XCTAssertEqual(CodeSnooze.wakeLabel(until: date(2026, 12, 9, 14, 1, second: 10), now: now), "1m")
            XCTAssertEqual(CodeSnooze.wakeLabel(until: date(2026, 12, 9, 14, 0, second: 55), now: now), "1m")
            XCTAssertEqual(CodeSnooze.wakeLabel(until: date(2026, 12, 9, 14, 59), now: now), "59m")
            XCTAssertEqual(CodeSnooze.wakeLabel(until: date(2026, 12, 9, 15), now: now), "1h")
            XCTAssertEqual(CodeSnooze.wakeLabel(until: date(2026, 12, 9, 15, 1), now: now), "2h")
            XCTAssertEqual(CodeSnooze.wakeLabel(until: date(2026, 12, 10, 9), now: now), "19h")
            XCTAssertEqual(CodeSnooze.wakeLabel(until: date(2026, 12, 10, 14), now: now), "1d")
            XCTAssertEqual(CodeSnooze.wakeLabel(until: date(2026, 12, 14, 9), now: now), "5d")
        }
        MorphLocalization.withLanguage(.ko) {
            XCTAssertEqual(CodeSnooze.wakeLabel(until: date(2026, 12, 9, 13), now: now), "곧")
            XCTAssertEqual(CodeSnooze.wakeLabel(until: date(2026, 12, 9, 14, 59), now: now), "59분")
            XCTAssertEqual(CodeSnooze.wakeLabel(until: date(2026, 12, 9, 15, 1), now: now), "2시간")
            XCTAssertEqual(CodeSnooze.wakeLabel(until: date(2026, 12, 14, 9), now: now), "5일")
        }
    }

    func testWakeDescription() {
        let now = date(2026, 12, 9, 14)
        MorphLocalization.withLanguage(.en) {
            XCTAssertNil(CodeSnooze.wakeDescription(until: nil, now: now, calendar: calendar, locale: en))
            XCTAssertEqual(CodeSnooze.wakeDescription(until: date(2026, 12, 9, 18), now: now, calendar: calendar, locale: en), "6:00 PM")
            XCTAssertEqual(CodeSnooze.wakeDescription(until: date(2026, 12, 10, 9), now: now, calendar: calendar, locale: en), "Tomorrow 9:00 AM")
            XCTAssertEqual(CodeSnooze.wakeDescription(until: date(2026, 12, 14, 9), now: now, calendar: calendar, locale: en), "Mon 9:00 AM")
            XCTAssertEqual(CodeSnooze.wakeDescription(until: date(2027, 1, 5, 9), now: now, calendar: calendar, locale: en), "Jan 5 9:00 AM")
            XCTAssertEqual(
                CodeSnooze.wakeDescription(until: ISO8601DateFormatter().date(from: CodeSnooze.indefiniteUntilISO), now: now, calendar: calendar, locale: en),
                "Indefinitely"
            )
        }
        MorphLocalization.withLanguage(.ko) {
            XCTAssertEqual(CodeSnooze.wakeDescription(until: date(2026, 12, 10, 9), now: now, calendar: calendar, locale: ko), "내일 오전 9:00")
            XCTAssertEqual(CodeSnooze.wakeDescription(until: date(2026, 12, 14, 9), now: now, calendar: calendar, locale: ko), "월 오전 9:00")
        }
    }

    func testQuickActionsOnHover() {
        // Snooze shows on hover while a turn runs; archive does not.
        XCTAssertEqual(
            CodeThreadTrailingAccessory.resolve(visualStatus: .running, isRunning: true, isHovered: true, allowsQuickArchive: true, allowsQuickSnooze: true),
            .quickActions(snooze: true, archive: false)
        )
        XCTAssertEqual(
            CodeThreadTrailingAccessory.resolve(visualStatus: .idle, isRunning: false, isHovered: true, allowsQuickArchive: true, allowsQuickSnooze: true),
            .quickActions(snooze: true, archive: true)
        )
        XCTAssertEqual(
            CodeThreadTrailingAccessory.resolve(visualStatus: .awaitingAction, isRunning: false, isHovered: false, allowsQuickArchive: true, allowsQuickSnooze: true),
            .statusDot(.awaitingAction)
        )
        // An open snooze menu keeps the buttons after the pointer leaves the row.
        XCTAssertEqual(
            CodeThreadTrailingAccessory.resolve(
                visualStatus: .completedUnread, isRunning: false, isHovered: false,
                allowsQuickArchive: true, allowsQuickSnooze: true, keepsQuickActions: true
            ),
            .quickActions(snooze: true, archive: true)
        )
        // A phone has no hover and no quick buttons.
        XCTAssertEqual(
            CodeThreadTrailingAccessory.resolve(visualStatus: .running, isRunning: true, isHovered: false, allowsQuickArchive: false),
            .spinner
        )
    }
}
