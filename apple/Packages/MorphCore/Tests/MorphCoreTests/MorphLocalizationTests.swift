import XCTest
@testable import MorphCore

final class MorphLocalizationTests: XCTestCase {
    func testBundlesLoadAndSwitchBetweenKoreanAndEnglish() throws {
        let en = try XCTUnwrap(MorphLocalization.stringsTable(for: "en"), "en.lproj/Localizable.strings must load")
        let ko = try XCTUnwrap(MorphLocalization.stringsTable(for: "ko"), "ko.lproj/Localizable.strings must load")
        XCTAssertFalse(en.isEmpty)
        XCTAssertEqual(Set(en.keys), Set(ko.keys), "en and ko Localizable.strings must have identical key sets")

        let enVal = MorphLocalization.withLanguage(.en) { L("System") }
        let koVal = MorphLocalization.withLanguage(.ko) { L("System") }
        XCTAssertEqual(enVal, "System")
        XCTAssertEqual(koVal, "시스템")
    }

    func testAllKeysHaveNonEmptyValuesAndMatchingPlaceholders() throws {
        let en = try XCTUnwrap(MorphLocalization.stringsTable(for: "en"))
        let ko = try XCTUnwrap(MorphLocalization.stringsTable(for: "ko"))

        let placeholderRegex = try NSRegularExpression(pattern: #"%(?:\d+\$)?@"#)
        func placeholders(in s: String) -> [String] {
            let range = NSRange(s.startIndex..<s.endIndex, in: s)
            return placeholderRegex.matches(in: s, range: range).compactMap {
                Range($0.range, in: s).map { String(s[$0]) }
            }.sorted()
        }

        for (key, enVal) in en {
            XCTAssertFalse(enVal.isEmpty, "Empty EN value for key: \(key)")
            XCTAssertNotEqual(key, "%@", "Bare placeholder key '%@' is forbidden")
            let koVal = try XCTUnwrap(ko[key], "Missing KO value for key: \(key)")
            XCTAssertFalse(koVal.isEmpty, "Empty KO value for key: \(key)")
            XCTAssertEqual(
                placeholders(in: enVal),
                placeholders(in: koVal),
                "Placeholder mismatch for key '\(key)': EN='\(enVal)' vs KO='\(koVal)'"
            )
        }
    }

    func testAcceptLanguageHeaderFollowsActiveLanguage() {
        let enHeader = MorphLocalization.withLanguage(.en) { MorphLocalization.acceptLanguageHeader }
        let koHeader = MorphLocalization.withLanguage(.ko) { MorphLocalization.acceptLanguageHeader }
        XCTAssertTrue(enHeader.hasPrefix("en"))
        XCTAssertTrue(koHeader.hasPrefix("ko"))
    }

    func testBilingualDomainFormattingAndScheduleLabels() {
        MorphLocalization.withLanguage(.en) {
            XCTAssertEqual(CodeScheduleCadence.label(for: "FREQ=DAILY;BYHOUR=9;BYMINUTE=0"), "Daily 09:00")
            XCTAssertEqual(CodeScheduleCadence.label(for: "RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;BYHOUR=9;BYMINUTE=30"), "Weekdays 09:30")
            XCTAssertEqual(CodeScheduleCadence.shortLabel(for: "FREQ=MINUTELY;INTERVAL=30"), "Every 30 min")
            XCTAssertEqual(CodeAccessMode.fullAccess.label, "Full access")
            XCTAssertEqual(CodeLoopCommand.parse("/loop 5m check"), .start(rrule: "FREQ=MINUTELY;INTERVAL=5", intervalLabel: "Every 5 min", prompt: "check"))
            XCTAssertEqual(CodeLoopCommand.parse("/loop 1시간 check"), .start(rrule: "FREQ=HOURLY", intervalLabel: "Hourly", prompt: "check"))
            XCTAssertEqual(CodeLoopCommand.parse("/loop 1일 check"), .start(rrule: "FREQ=DAILY", intervalLabel: "Daily", prompt: "check"))
        }
        MorphLocalization.withLanguage(.ko) {
            XCTAssertEqual(CodeScheduleCadence.label(for: "FREQ=DAILY;BYHOUR=9;BYMINUTE=0"), "매일 09:00")
            XCTAssertEqual(CodeScheduleCadence.label(for: "RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;BYHOUR=9;BYMINUTE=30"), "평일 09:30")
            XCTAssertEqual(CodeScheduleCadence.shortLabel(for: "FREQ=MINUTELY;INTERVAL=30"), "30분마다")
            XCTAssertEqual(CodeAccessMode.fullAccess.label, "전체 접근")
            XCTAssertEqual(CodeLoopCommand.parse("/loop 5m 확인"), .start(rrule: "FREQ=MINUTELY;INTERVAL=5", intervalLabel: "5분마다", prompt: "확인"))
        }
    }

    func testCompactionMarkerRecognizesBothKoreanAndEnglish() {
        let koMsg = CodeMessage(id: "m1", threadId: "t1", role: "system", content: "[대화 요약]\n내용", createdAt: "x")
        let enMsg = CodeMessage(id: "m2", threadId: "t1", role: "system", content: "[Conversation Summary]\nDetails", createdAt: "x")
        let enCompact = CodeMessage(id: "m3", threadId: "t1", role: "system", content: "Conversation context has been compacted.", createdAt: "x")
        XCTAssertTrue(koMsg.isCompactionMarker)
        XCTAssertTrue(enMsg.isCompactionMarker)
        XCTAssertTrue(enCompact.isCompactionMarker)
    }
}
