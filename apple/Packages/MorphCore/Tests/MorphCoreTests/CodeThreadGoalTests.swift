import XCTest
@testable import MorphCore

final class CodeThreadGoalTests: XCTestCase {
    private let threadJSON = #"{"id":"t1","projectId":"p1","memberId":"aaron","title":"목표","model":"m","provider":"agy","executionTarget":"cloud","status":"idle","unreadCount":0,"createdAt":"x","updatedAt":"y"}"#

    func testGoalDecodesGoWireFormatWithCriteria() throws {
        let json = #"{"text":"CI 통과","status":"active","criteria":["테스트 통과","lint 0"],"iteration":3,"createdAt":"2026-12-11T00:00:00Z","updatedAt":"2026-12-11T01:00:00Z"}"#
        let goal = try JSONDecoder().decode(CodeThreadGoal.self, from: Data(json.utf8))
        XCTAssertEqual(goal.text, "CI 통과")
        XCTAssertEqual(goal.status, .active)
        XCTAssertEqual(goal.criteria, ["테스트 통과", "lint 0"])
        XCTAssertEqual(goal.iteration, 3)
        XCTAssertEqual(goal.createdAt, "2026-12-11T00:00:00Z")
        XCTAssertEqual(goal.updatedAt, "2026-12-11T01:00:00Z")

        let roundTrip = try JSONDecoder().decode(CodeThreadGoal.self, from: JSONEncoder().encode(goal))
        XCTAssertEqual(roundTrip, goal)
    }

    func testGoalWithoutCriteriaRoundTripsAndOmitsKey() throws {
        let json = #"{"text":"배포","status":"paused","iteration":0,"createdAt":"a","updatedAt":"b"}"#
        let goal = try JSONDecoder().decode(CodeThreadGoal.self, from: Data(json.utf8))
        XCTAssertNil(goal.criteria)
        XCTAssertEqual(goal.status, .paused)

        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(goal)) as? [String: Any]
        XCTAssertNil(encoded?["criteria"])
        XCTAssertEqual(encoded?["status"] as? String, "paused")
        XCTAssertEqual(try JSONDecoder().decode(CodeThreadGoal.self, from: JSONEncoder().encode(goal)), goal)
    }

    func testEnvelopeDecodesNullAndPresentGoal() throws {
        XCTAssertNil(try JSONDecoder().decode(CodeThreadGoalEnvelope.self, from: Data(#"{"goal":null}"#.utf8)).goal)
        let present = #"{"goal":{"text":"x","status":"completed","iteration":5,"createdAt":"a","updatedAt":"b"}}"#
        XCTAssertEqual(try JSONDecoder().decode(CodeThreadGoalEnvelope.self, from: Data(present.utf8)).goal?.status, .completed)
    }

    func testRequestEncodesOnlyGivenFields() throws {
        let patch = try JSONSerialization.jsonObject(with: JSONEncoder().encode(CodeThreadGoalRequest(status: .paused))) as? [String: Any]
        XCTAssertEqual(patch?.count, 1)
        XCTAssertEqual(patch?["status"] as? String, "paused")
    }

    func testThreadDecodesWithAndWithoutGoal() throws {
        let plain = try JSONDecoder().decode(CodeThread.self, from: Data(threadJSON.utf8))
        XCTAssertNil(plain.goal)

        var withGoal = threadJSON
        withGoal.removeLast()
        withGoal += #","goal":{"text":"CI 통과","status":"active","criteria":["green"],"iteration":2,"createdAt":"a","updatedAt":"b"}}"#
        let thread = try JSONDecoder().decode(CodeThread.self, from: Data(withGoal.utf8))
        XCTAssertEqual(thread.goal?.text, "CI 통과")
        XCTAssertEqual(thread.goal?.iteration, 2)
        XCTAssertEqual(try JSONDecoder().decode(CodeThread.self, from: JSONEncoder().encode(thread)), thread)
    }

    func testSendResponseDecodesGoalControlWithoutUserMessage() throws {
        let json = #"{"goalControl":true,"action":"pause","goal":{"text":"CI 통과","status":"paused","iteration":1,"createdAt":"a","updatedAt":"b"},"notice":"목표를 일시정지했습니다.","thread":"# + threadJSON + "}"
        let response = try JSONDecoder().decode(CodeSendMessageResponse.self, from: Data(json.utf8))
        XCTAssertTrue(response.isGoalControl)
        XCTAssertEqual(response.goalAction, .pause)
        XCTAssertEqual(response.goal?.status, .paused)
        XCTAssertEqual(response.notice, "목표를 일시정지했습니다.")
        XCTAssertEqual(response.thread.id, "t1")
        XCTAssertEqual(response.userMessage.id, "")
        XCTAssertNil(response.reply)
    }

    func testSendResponseWithoutGoalFieldsStillDecodes() throws {
        let json = #"{"thread":"# + threadJSON + #","userMessage":{"id":"m1","threadId":"t1","role":"user","content":"hi","createdAt":"x"}}"#
        let response = try JSONDecoder().decode(CodeSendMessageResponse.self, from: Data(json.utf8))
        XCTAssertFalse(response.isGoalControl)
        XCTAssertNil(response.goalControl)
        XCTAssertNil(response.action)
        XCTAssertNil(response.goal)
        XCTAssertEqual(response.userMessage.id, "m1")
    }

    func testSendResponseWithoutUserMessageFailsWhenNotGoalControl() {
        let json = #"{"thread":"# + threadJSON + "}"
        XCTAssertThrowsError(try JSONDecoder().decode(CodeSendMessageResponse.self, from: Data(json.utf8)))
    }

    func testParseSlashCommandMirrorsDaemon() {
        func parse(_ raw: String) -> String? {
            CodeThreadGoal.parseSlashCommand(raw).map { "\($0.action.rawValue)|\($0.arg)" }
        }
        XCTAssertEqual(parse("/goal"), "status|")
        XCTAssertEqual(parse("  /goal  "), "status|")
        XCTAssertEqual(parse("/goal status"), "status|")
        XCTAssertEqual(parse("/GOAL Pause"), "pause|")
        XCTAssertEqual(parse("/goal resume"), "resume|")
        XCTAssertEqual(parse("/goal done"), "done|")
        XCTAssertEqual(parse("/goal complete"), "done|")
        XCTAssertEqual(parse("/goal clear"), "clear|")
        XCTAssertEqual(parse("/goal CI 전부 통과시키기"), "set|CI 전부 통과시키기")
        XCTAssertEqual(parse("/goal\tship it"), "set|ship it")
        XCTAssertNil(parse("/goals"))
        XCTAssertNil(parse("/go"))
        XCTAssertNil(parse("goal pause"))
        XCTAssertNil(parse("hello /goal"))
    }
}
