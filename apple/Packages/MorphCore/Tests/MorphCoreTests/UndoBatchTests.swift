import XCTest
@testable import MorphCore

final class UndoBatchTests: XCTestCase {
    private struct Item: Identifiable, Equatable {
        let id: String
        let value: Int
    }

    func testArchiveUndoPopsOnlyOneThreadInClickOrderEvenWhenRepliesAreReversed() {
        var history = CodeArchiveUndo()
        let first = ContinuousClock.now
        history.record(id: "b", at: first.advanced(by: .milliseconds(1)), reopen: false)
        history.record(id: "a", at: first, reopen: true)
        let latest = history.popLast()
        XCTAssertEqual(latest?.id, "b")
        XCTAssertEqual(latest?.reopen, false)
        XCTAssertFalse(history.isEmpty)
        let earlier = history.popLast()
        XCTAssertEqual(earlier?.id, "a")
        XCTAssertEqual(earlier?.reopen, true)
        XCTAssertTrue(history.isEmpty)
        XCTAssertNil(history.popLast())
    }

    func testKeepsItemsOldestFirstAndAnItemChangedTwiceGoesBackToBeforeTheFirstChange() {
        var batch = UndoBatch<Item>()
        XCTAssertTrue(batch.isEmpty)
        batch.add(Item(id: "a", value: 1), movedOn: false, selectionAfter: nil)
        batch.add(Item(id: "b", value: 2), movedOn: false, selectionAfter: nil)
        batch.add(Item(id: "a", value: 9), movedOn: false, selectionAfter: nil)
        XCTAssertEqual(batch.entries, [Item(id: "a", value: 1), Item(id: "b", value: 2)])
        XCTAssertEqual(batch.count, 2)
        XCTAssertFalse(batch.isEmpty)
    }

    func testReopensTheMovedItemOnlyWhileTheItemThatOpenedInItsPlaceIsStillOpen() {
        var batch = UndoBatch<Item>()
        batch.add(Item(id: "a", value: 1), movedOn: true, selectionAfter: "b")
        XCTAssertEqual(batch.reselection(currentSelection: "b"), "a")
        XCTAssertNil(batch.reselection(currentSelection: "c"), "the member opened something else meanwhile")
        XCTAssertNil(batch.reselection(currentSelection: nil))
    }

    func testReopensTheMovedItemWhenNothingOpenedInItsPlace() {
        var batch = UndoBatch<Item>()
        batch.add(Item(id: "a", value: 1), movedOn: true, selectionAfter: nil)
        XCTAssertEqual(batch.reselection(currentSelection: nil), "a")
        XCTAssertNil(batch.reselection(currentSelection: "b"))
    }

    func testLeavesTheSelectionAloneWhenNoActionMovedTheOpenItem() {
        var batch = UndoBatch<Item>()
        batch.add(Item(id: "a", value: 1), movedOn: false, selectionAfter: "x")
        XCTAssertNil(batch.reselection(currentSelection: "x"))
        XCTAssertNil(batch.reselection(currentSelection: nil))
    }

    func testASecondMoveKeepsTheFirstMovedItemAndFollowsTheLatestReplacement() {
        var batch = UndoBatch<Item>()
        // `a` was open and `b` opened in its place; then `b` went away too and `c` opened.
        batch.add(Item(id: "a", value: 1), movedOn: true, selectionAfter: "b")
        batch.add(Item(id: "b", value: 2), movedOn: true, selectionAfter: "c")
        XCTAssertEqual(batch.reselection(currentSelection: "c"), "a")
        XCTAssertNil(batch.reselection(currentSelection: "b"))
        // An item that was not open does not change what Undo reopens.
        batch.add(Item(id: "d", value: 4), movedOn: false, selectionAfter: "c")
        XCTAssertEqual(batch.reselection(currentSelection: "c"), "a")
    }

    func testNoticeTextsInEnglish() {
        MorphLocalization.withLanguage(.en) {
            XCTAssertEqual(UndoNoticeText.codeArchive(count: 1, archived: true), "Archived thread.")
            XCTAssertEqual(UndoNoticeText.codeArchive(count: 3, archived: true), "Archived 3 threads.")
            XCTAssertEqual(UndoNoticeText.codeArchive(count: 1, archived: false), "Unarchived thread.")
            XCTAssertEqual(UndoNoticeText.codeArchive(count: 2, archived: false), "Unarchived 2 threads.")
            XCTAssertEqual(UndoNoticeText.codeArchiveUndone(count: 1, archived: true), "Undid archive.")
            XCTAssertEqual(UndoNoticeText.codeArchiveUndone(count: 2, archived: true), "Undid archive of 2 threads.")
            XCTAssertEqual(UndoNoticeText.codeArchiveUndone(count: 1, archived: false), "Moved the thread back to the archive.")
            XCTAssertEqual(UndoNoticeText.codeArchiveUndone(count: 2, archived: false), "Moved 2 threads back to the archive.")

            XCTAssertEqual(UndoNoticeText.chatArchive(count: 1, archived: true), "Archived conversation.")
            XCTAssertEqual(UndoNoticeText.chatArchive(count: 4, archived: true), "Archived 4 conversations.")
            XCTAssertEqual(UndoNoticeText.chatArchive(count: 1, archived: false), "Restored conversation to Inbox.")
            XCTAssertEqual(UndoNoticeText.chatArchive(count: 2, archived: false), "Restored 2 conversations to Inbox.")
            XCTAssertEqual(UndoNoticeText.chatArchiveUndone(count: 1, archived: true), "Undid archive.")
            XCTAssertEqual(UndoNoticeText.chatArchiveUndone(count: 4, archived: true), "Undid archive of 4 conversations.")
            XCTAssertEqual(UndoNoticeText.chatArchiveUndone(count: 1, archived: false), "Moved the conversation back to the archive.")
            XCTAssertEqual(UndoNoticeText.chatArchiveUndone(count: 2, archived: false), "Moved 2 conversations back to the archive.")

            XCTAssertEqual(UndoNoticeText.chatSnoozeUndone(count: 1), "Undid snooze.")
            XCTAssertEqual(UndoNoticeText.chatSnoozeUndone(count: 3), "Undid snooze of 3 conversations.")
            XCTAssertEqual(UndoNoticeText.chatUnsnoozed, "Unsnoozed conversation.")
        }
    }

    func testNoticeTextsInKorean() {
        MorphLocalization.withLanguage(.ko) {
            XCTAssertEqual(UndoNoticeText.codeArchive(count: 1, archived: true), "스레드를 보관했습니다.")
            XCTAssertEqual(UndoNoticeText.codeArchive(count: 3, archived: true), "스레드 3개를 보관했습니다.")
            XCTAssertEqual(UndoNoticeText.codeArchive(count: 1, archived: false), "스레드를 목록으로 되돌렸습니다.")
            XCTAssertEqual(UndoNoticeText.codeArchiveUndone(count: 1, archived: true), "보관을 취소했습니다.")
            XCTAssertEqual(UndoNoticeText.codeArchiveUndone(count: 1, archived: false), "스레드를 다시 보관했습니다.")
            XCTAssertEqual(UndoNoticeText.chatArchive(count: 1, archived: true), "대화를 보관했습니다.")
            XCTAssertEqual(UndoNoticeText.chatArchive(count: 2, archived: false), "대화 2개를 수신함으로 복원했습니다.")
            XCTAssertEqual(UndoNoticeText.chatArchiveUndone(count: 4, archived: true), "대화 4개의 보관을 취소했습니다.")
            XCTAssertEqual(UndoNoticeText.chatSnoozeUndone(count: 1), "스누즈를 취소했습니다.")
            XCTAssertEqual(UndoNoticeText.chatUnsnoozed, "스누즈를 해제했습니다.")
        }
    }

    func testChatSnoozeNoticeSaysWhenTheConversationComesBack() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Seoul")!
        // Wednesday, 2 PM.
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 14))!
        let evening = calendar.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 18))!
        let tomorrow = calendar.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 9))!
        MorphLocalization.withLanguage(.en) {
            let en = Locale(identifier: "en_US")
            XCTAssertEqual(UndoNoticeText.chatSnooze(count: 1, until: evening, now: now, calendar: calendar, locale: en), "Snoozed until 6:00 PM.")
            XCTAssertEqual(UndoNoticeText.chatSnooze(count: 1, until: tomorrow, now: now, calendar: calendar, locale: en), "Snoozed until Tomorrow 9:00 AM.")
            XCTAssertEqual(UndoNoticeText.chatSnooze(count: 1, until: nil, now: now, calendar: calendar, locale: en), "Snoozed conversation.")
            XCTAssertEqual(UndoNoticeText.chatSnooze(count: 2, until: tomorrow, now: now, calendar: calendar, locale: en), "Snoozed 2 conversations.")
        }
        MorphLocalization.withLanguage(.ko) {
            let ko = Locale(identifier: "ko_KR")
            XCTAssertEqual(UndoNoticeText.chatSnooze(count: 1, until: tomorrow, now: now, calendar: calendar, locale: ko), "내일 오전 9:00에 다시 표시됩니다.")
            XCTAssertEqual(UndoNoticeText.chatSnooze(count: 2, until: tomorrow, now: now, calendar: calendar, locale: ko), "대화 2개를 스누즈했습니다.")
        }
    }
}
