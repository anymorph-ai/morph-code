import XCTest
@testable import MorphCore

final class CodeComposerDraftTests: XCTestCase {
    private func sampleImage(id: String = "img-1", name: String = "photo.png") -> CodeImageAttachment {
        CodeImageAttachment(
            id: id,
            name: name,
            mimeType: "image/png",
            dataBase64: Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString()
        )
    }

    func testNewThreadDraftKeyIsSharedAcrossProjects() {
        XCTAssertEqual(CodeComposerDraftKey.key(forSelectedThreadId: nil), "new")
        XCTAssertEqual(CodeComposerDraftKey.key(forSelectedThreadId: ""), "new")
        XCTAssertEqual(CodeComposerDraftKey.newThread, "new")
    }

    func testExistingThreadDraftKeyUsesThreadPrefix() {
        XCTAssertEqual(CodeComposerDraftKey.key(forSelectedThreadId: "th-123"), "thread:th-123")
        XCTAssertEqual(CodeComposerDraftKey.thread("th-123"), "thread:th-123")
    }

    func testDraftWithOnlyAttachmentIsNotEmpty() {
        let draft = CodeComposerDraft(text: "   \n ", attachments: [sampleImage()])
        XCTAssertFalse(draft.isEmpty)
    }

    func testDraftWithWhitespaceAndNoAttachmentsIsEmpty() {
        let draft = CodeComposerDraft(text: "   \n\t ", attachments: [])
        XCTAssertTrue(draft.isEmpty)
    }

    func testSwitchingFromNewThreadToThreadAndBackPreservesAttachments() {
        var drafts: [String: CodeComposerDraft] = [:]
        var activeThreadId: String? = nil
        var composerText = ""
        var composerAttachments: [CodeImageAttachment] = []

        func saveDraft() {
            let key = CodeComposerDraftKey.key(forSelectedThreadId: activeThreadId)
            let draft = CodeComposerDraft(text: composerText, attachments: composerAttachments)
            if draft.isEmpty {
                drafts.removeValue(forKey: key)
            } else {
                drafts[key] = draft
            }
        }

        func restoreDraft() {
            let key = CodeComposerDraftKey.key(forSelectedThreadId: activeThreadId)
            let draft = drafts[key] ?? CodeComposerDraft()
            composerText = draft.text
            composerAttachments = draft.attachments
        }

        // Attach a photo in new-thread compose (with no text).
        let photo = sampleImage()
        composerAttachments.append(photo)

        // Switch to another thread: save BEFORE changing activeThreadId.
        saveDraft()
        activeThreadId = "th-other"
        restoreDraft()

        XCTAssertTrue(composerAttachments.isEmpty)
        XCTAssertEqual(composerText, "")

        // Type something in the other thread.
        composerText = "다른 스레드 초안"

        // Return to new-thread compose (even if opened under a different project).
        saveDraft()
        activeThreadId = nil
        restoreDraft()

        XCTAssertEqual(composerAttachments, [photo])
        XCTAssertEqual(composerText, "")
        XCTAssertEqual(drafts["thread:th-other"]?.text, "다른 스레드 초안")
    }
}
