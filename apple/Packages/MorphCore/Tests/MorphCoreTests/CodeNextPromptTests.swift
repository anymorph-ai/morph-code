import XCTest
@testable import MorphCore

final class CodeNextPromptTests: XCTestCase {
    func testThreadDecodesItsSuggestedNextRequest() throws {
        let json = #"{"id":"cth-1","projectId":"p","memberId":"aaron","title":"t","model":"m","provider":"claude","executionTarget":"cloud","status":"idle","unreadCount":0,"nextPrompt":"배포 ㄱㄱ","createdAt":"2026-12-04T00:00:00Z","updatedAt":"2026-12-04T00:00:00Z"}"#
        let thread = try JSONDecoder().decode(CodeThread.self, from: Data(json.utf8))
        XCTAssertEqual(thread.nextPrompt, "배포 ㄱㄱ")

        let without = json.replacingOccurrences(of: #","nextPrompt":"배포 ㄱㄱ""#, with: "")
        XCTAssertNil(try JSONDecoder().decode(CodeThread.self, from: Data(without.utf8)).nextPrompt)
    }

    func testSuggestionShowsOnlyInAnEmptyIdleComposer() {
        XCTAssertEqual(CodeNextPrompt.shown("배포 ㄱㄱ", composerText: "", hasAttachments: false, isBusy: false, isDictating: false), "배포 ㄱㄱ")
        XCTAssertEqual(CodeNextPrompt.shown("  배포 ㄱㄱ \n", composerText: " \n", hasAttachments: false, isBusy: false, isDictating: false), "배포 ㄱㄱ")
        XCTAssertNil(CodeNextPrompt.shown("배포 ㄱㄱ", composerText: "테", hasAttachments: false, isBusy: false, isDictating: false))
        XCTAssertNil(CodeNextPrompt.shown("배포 ㄱㄱ", composerText: "", hasAttachments: true, isBusy: false, isDictating: false))
        XCTAssertNil(CodeNextPrompt.shown("배포 ㄱㄱ", composerText: "", hasAttachments: false, isBusy: true, isDictating: false))
        XCTAssertNil(CodeNextPrompt.shown("배포 ㄱㄱ", composerText: "", hasAttachments: false, isBusy: false, isDictating: true))
        XCTAssertNil(CodeNextPrompt.shown("   ", composerText: "", hasAttachments: false, isBusy: false, isDictating: false))
        XCTAssertNil(CodeNextPrompt.shown(nil, composerText: "", hasAttachments: false, isBusy: false, isDictating: false))
    }
}
