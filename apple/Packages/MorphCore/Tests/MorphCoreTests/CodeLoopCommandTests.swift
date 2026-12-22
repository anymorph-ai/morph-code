import XCTest
@testable import MorphCore

final class CodeLoopCommandTests: XCTestCase {
    override func invokeTest() {
        MorphLocalization.withLanguage(.ko) { super.invokeTest() }
    }

    func testNonLoopTextReturnsNil() {
        XCTAssertNil(CodeLoopCommand.parse("일반 질문입니다"))
        XCTAssertNil(CodeLoopCommand.parse("/compact"))
        XCTAssertNil(CodeLoopCommand.parse("/looping something"))
    }

    func testParsesMinuteHourDayAndKoreanIntervals() {
        XCTAssertEqual(
            CodeLoopCommand.parse("/loop 1m 빌드 통과 여부 확인해줘"),
            .start(rrule: "FREQ=MINUTELY;INTERVAL=1", intervalLabel: "1분마다", prompt: "빌드 통과 여부 확인해줘")
        )
        XCTAssertEqual(
            CodeLoopCommand.parse("/loop 5분 CI 상태 체크"),
            .start(rrule: "FREQ=MINUTELY;INTERVAL=5", intervalLabel: "5분마다", prompt: "CI 상태 체크")
        )
        XCTAssertEqual(
            CodeLoopCommand.parse("/loop 2h PR 코멘트 정리"),
            .start(rrule: "FREQ=HOURLY;INTERVAL=2", intervalLabel: "2시간마다", prompt: "PR 코멘트 정리")
        )
        XCTAssertEqual(
            CodeLoopCommand.parse("/loop 1h 에러 로그 확인"),
            .start(rrule: "FREQ=HOURLY", intervalLabel: "매시간", prompt: "에러 로그 확인")
        )
        XCTAssertEqual(
            CodeLoopCommand.parse("/loop 1d 배포 상태 점검"),
            .start(rrule: "FREQ=DAILY", intervalLabel: "매일", prompt: "배포 상태 점검")
        )
    }

    func testDefaultsToTenMinutesWhenIntervalOmitted() {
        XCTAssertEqual(
            CodeLoopCommand.parse("/loop 테스트 실패 있는지 계속 봐줘"),
            .start(rrule: "FREQ=MINUTELY;INTERVAL=10", intervalLabel: "10분마다", prompt: "테스트 실패 있는지 계속 봐줘")
        )
    }

    func testParsesStopAndHelp() {
        XCTAssertEqual(CodeLoopCommand.parse("/loop stop"), .stop)
        XCTAssertEqual(CodeLoopCommand.parse("/loop 중지"), .stop)
        if case .help = CodeLoopCommand.parse("/loop") {
            // expected
        } else {
            XCTFail("expected .help for bare /loop")
        }
        if case .help = CodeLoopCommand.parse("/loop 5m") {
            // expected
        } else {
            XCTFail("expected .help for interval without prompt")
        }
    }

    func testCadenceAllowsOneMinuteInterval() {
        let cadence = CodeScheduleCadence(kind: .everyMinutes, minuteInterval: 1)
        XCTAssertEqual(cadence.rrule, "FREQ=MINUTELY;INTERVAL=1")
    }
}
