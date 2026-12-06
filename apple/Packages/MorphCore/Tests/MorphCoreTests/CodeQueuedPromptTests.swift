import XCTest
@testable import MorphCore

final class CodeQueuedPromptTests: XCTestCase {
    private func item(_ prompt: String) -> CodeQueuedPrompt {
        CodeQueuedPrompt(id: "q1", prompt: prompt, createdAt: "2026-12-04T00:00:00Z")
    }

    func testPreviewLineKeepsASingleLinePrompt() {
        XCTAssertEqual(item("테스트 돌려줘").previewLine, "테스트 돌려줘")
    }

    func testPreviewLineJoinsLinesWithOneSpace() {
        XCTAssertEqual(item("첫 줄\n\n  둘째 줄\t셋째").previewLine, "첫 줄 둘째 줄 셋째")
    }

    func testPreviewLineTrimsEdges() {
        XCTAssertEqual(item("\n  다음 단계  \n").previewLine, "다음 단계")
    }
}
