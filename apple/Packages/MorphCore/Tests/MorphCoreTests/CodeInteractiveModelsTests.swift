import XCTest
@testable import MorphCore

final class CodeInteractiveModelsTests: XCTestCase {
    override func invokeTest() {
        MorphLocalization.withLanguage(.en) { super.invokeTest() }
    }

    func testLiveTimelineTracksQuestionRequiredAndAnswered() throws {
        let reqJSON = """
        {
          "type": "question_required",
          "threadId": "th-1",
          "question": {
            "id": "q-1",
            "threadId": "th-1",
            "projectId": "p-1",
            "memberId": "aaron",
            "title": "확인 필요",
            "message": "하나를 선택하세요",
            "questions": [
              {
                "id": "q1",
                "header": "방식",
                "question": "어떤 방식을 쓸까요?",
                "options": [
                  {"value": "1", "label": "A 방식"},
                  {"value": "2", "label": "B 방식"}
                ],
                "allowOther": true
              }
            ],
            "status": "pending",
            "createdAt": "2026-11-29T00:00:00Z"
          },
          "block": {
            "id": "blk-q-q-1",
            "kind": "question",
            "title": "확인 필요",
            "status": "pending",
            "questionId": "q-1"
          }
        }
        """
        let reqEv = try JSONDecoder().decode(CodeStreamEvent.self, from: Data(reqJSON.utf8))
        var timeline = CodeLiveTimeline()
        timeline.apply(reqEv)
        XCTAssertEqual(timeline.question?.id, "q-1")
        XCTAssertEqual(CodeTurnSummary.activity(timeline.entries, approval: nil, question: timeline.question), "Waiting for answer · 방식")

        let ansJSON = """
        {
          "type": "question_answered",
          "threadId": "th-1",
          "question": {
            "id": "q-1",
            "threadId": "th-1",
            "projectId": "p-1",
            "memberId": "aaron",
            "title": "확인 필요",
            "questions": [
              {"id": "q1", "question": "어떤 방식을 쓸까요?"}
            ],
            "status": "answered",
            "answers": {"q1": ["1"]},
            "createdAt": "2026-11-29T00:00:00Z",
            "answeredAt": "2026-11-29T00:01:00Z"
          },
          "block": {
            "id": "blk-q-q-1",
            "kind": "question",
            "title": "확인 필요",
            "status": "answered",
            "questionId": "q-1",
            "questionAnswers": {"q1": ["1"]}
          }
        }
        """
        let ansEv = try JSONDecoder().decode(CodeStreamEvent.self, from: Data(ansJSON.utf8))
        timeline.apply(ansEv)
        XCTAssertNil(timeline.question)
        let items = CodeTurnSummary.workItems(timeline.entries)
        XCTAssertEqual(items.count, 1)
    }


    func testGitFileDiffHunkDecoding() throws {
        let raw = """
        {
          "path": "app.swift",
          "staged": false,
          "additions": 2,
          "deletions": 1,
          "diff": "@@ -1,2 +1,3 @@\\n-old\\n+new\\n",
          "hunks": [
            {
              "index": 0,
              "header": "@@ -1,2 +1,3 @@",
              "oldStart": 1,
              "oldLines": 2,
              "newStart": 1,
              "newLines": 3,
              "patch": "diff --git a/app.swift b/app.swift\\n@@ -1,2 +1,3 @@\\n-old\\n+new\\n",
              "lines": ["@@ -1,2 +1,3 @@", "-old", "+new"]
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(CodeGitFileDiff.self, from: Data(raw.utf8))
        XCTAssertEqual(decoded.path, "app.swift")
        XCTAssertEqual(decoded.hunks.count, 1)
        XCTAssertEqual(decoded.hunks[0].newLines, 3)
    }

    func testQuestionOptionWithoutValueFallsBackToLabel() throws {
        let raw = """
        [{"value": "", "label": "거절해서 지우기"}, {"label": "그대로 두기"}, {"value": "keep", "label": "유지"}]
        """
        let options = try JSONDecoder().decode([CodeQuestionOption].self, from: Data(raw.utf8))
        XCTAssertEqual(options.map(\.value), ["거절해서 지우기", "그대로 두기", "keep"])
        XCTAssertEqual(Set(options.map(\.id)).count, 3)
    }
}
