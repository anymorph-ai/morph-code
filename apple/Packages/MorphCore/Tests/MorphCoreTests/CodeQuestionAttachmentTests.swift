import XCTest
@testable import MorphCore

final class CodeQuestionAttachmentTests: XCTestCase {
    private func bytes(_ count: Int) -> Data { Data(repeating: 0x41, count: count) }

    func testMakeImageAttachment() throws {
        let data = Data([0x89, 0x50, 0x4E, 0x47])
        let attachment = try CodeQuestionAttachment.make(fileName: "shot.png", mimeType: "image/png", data: data)
        XCTAssertEqual(attachment.name, "shot.png")
        XCTAssertEqual(attachment.mimeType, "image/png")
        XCTAssertTrue(attachment.isImage)
        XCTAssertEqual(attachment.sizeBytes, 4)
        XCTAssertEqual(attachment.dataBase64, data.base64EncodedString())
        XCTAssertEqual(attachment.formattedSize, "4 B")
    }

    func testMakeTextAttachmentDefaultsMimeType() throws {
        let attachment = try CodeQuestionAttachment.make(fileName: "notes.txt", mimeType: "  ", data: Data("hello".utf8))
        XCTAssertEqual(attachment.mimeType, "application/octet-stream")
        XCTAssertFalse(attachment.isImage)
        let text = try CodeQuestionAttachment.make(fileName: "a.txt", mimeType: "text/plain", data: bytes(2048))
        XCTAssertEqual(text.formattedSize, "2.0 KB")
    }

    func testSanitizesPathTraversal() throws {
        let a = try CodeQuestionAttachment.make(fileName: "../../notes.txt", mimeType: "text/plain", data: Data("x".utf8))
        XCTAssertEqual(a.name, "notes.txt")
        let b = try CodeQuestionAttachment.make(fileName: "..\\..\\win.txt", mimeType: "text/plain", data: Data("x".utf8))
        XCTAssertEqual(b.name, "win.txt")
    }

    func testRejectsInvalidFileNames() {
        for name in ["", "   ", ".", "..", "dir/..", "bad\u{0007}name.txt", "line\nbreak.txt"] {
            XCTAssertThrowsError(try CodeQuestionAttachment.make(fileName: name, mimeType: "text/plain", data: Data("x".utf8)), name) {
                XCTAssertEqual($0 as? CodeQuestionAttachmentError, .invalidFileName, name)
            }
        }
    }

    func testRejectsEmptyData() {
        XCTAssertThrowsError(try CodeQuestionAttachment.make(fileName: "empty.txt", mimeType: "text/plain", data: Data())) {
            XCTAssertEqual($0 as? CodeQuestionAttachmentError, .emptyFile(name: "empty.txt"))
        }
    }

    func testRejectsMoreThanMaxCount() throws {
        var existing: [CodeQuestionAttachment] = []
        for i in 0..<CodeQuestionAttachmentLimits.maxCount {
            existing.append(try CodeQuestionAttachment.make(fileName: "f\(i).txt", mimeType: "text/plain", data: Data("x".utf8), existing: existing))
        }
        XCTAssertEqual(existing.count, 6)
        XCTAssertThrowsError(try CodeQuestionAttachment.make(fileName: "f7.txt", mimeType: "text/plain", data: Data("x".utf8), existing: existing)) {
            XCTAssertEqual($0 as? CodeQuestionAttachmentError, .tooManyAttachments)
        }
    }

    func testRejectsSingleFileOverLimit() throws {
        _ = try CodeQuestionAttachment.make(fileName: "ok.bin", mimeType: "", data: bytes(CodeQuestionAttachmentLimits.maxBytesPerFile))
        XCTAssertThrowsError(try CodeQuestionAttachment.make(fileName: "big.bin", mimeType: "", data: bytes(CodeQuestionAttachmentLimits.maxBytesPerFile + 1))) {
            XCTAssertEqual($0 as? CodeQuestionAttachmentError, .fileTooLarge(name: "big.bin", maxBytes: 5 * 1024 * 1024))
        }
    }

    func testRejectsTotalOverLimit() throws {
        let fourMB = bytes(4 * 1024 * 1024)
        var existing: [CodeQuestionAttachment] = []
        existing.append(try CodeQuestionAttachment.make(fileName: "a.bin", mimeType: "", data: fourMB, existing: existing))
        existing.append(try CodeQuestionAttachment.make(fileName: "b.bin", mimeType: "", data: fourMB, existing: existing))
        existing.append(try CodeQuestionAttachment.make(fileName: "c.bin", mimeType: "", data: fourMB, existing: existing))
        XCTAssertThrowsError(try CodeQuestionAttachment.make(fileName: "d.bin", mimeType: "", data: Data("x".utf8), existing: existing)) {
            XCTAssertEqual($0 as? CodeQuestionAttachmentError, .totalSizeTooLarge(maxBytes: 12 * 1024 * 1024))
        }
    }

    func testEncodingMatchesGoWireKeys() throws {
        let attachment = try CodeQuestionAttachment.make(fileName: "notes.txt", mimeType: "text/plain", data: Data("hi".utf8))
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(attachment)) as? [String: Any]
        XCTAssertEqual(Set(json?.keys.map { $0 } ?? []), ["name", "mimeType", "dataBase64", "sizeBytes"])
        XCTAssertEqual(json?["dataBase64"] as? String, "aGk=")
        XCTAssertEqual(json?["sizeBytes"] as? Int, 2)
        XCTAssertNil(json?["id"])
    }

    func testDecodesSummaryWithoutDataOrId() throws {
        let json = #"{"name":"shot.png","mimeType":"image/png","sizeBytes":2048}"#
        let attachment = try JSONDecoder().decode(CodeQuestionAttachment.self, from: Data(json.utf8))
        XCTAssertFalse(attachment.id.isEmpty)
        XCTAssertEqual(attachment.name, "shot.png")
        XCTAssertNil(attachment.dataBase64)
        XCTAssertEqual(attachment.sizeBytes, 2048)
        XCTAssertTrue(attachment.isImage)
        XCTAssertEqual(attachment.formattedSize, "2.0 KB")
    }

    func testUserQuestionDecodesOptionalAttachments() throws {
        let base = #""id":"q1","threadId":"t1","projectId":"p1","memberId":"m","questions":[],"status":"answered","createdAt":"2026-12-03T00:00:00Z""#
        let without = try JSONDecoder().decode(CodeUserQuestion.self, from: Data("{\(base)}".utf8))
        XCTAssertNil(without.attachments)
        let with = try JSONDecoder().decode(
            CodeUserQuestion.self,
            from: Data("{\(base),\"attachments\":[{\"name\":\"a.txt\",\"mimeType\":\"text/plain\",\"sizeBytes\":3}]}".utf8)
        )
        XCTAssertEqual(with.attachments?.count, 1)
        XCTAssertEqual(with.attachments?.first?.name, "a.txt")
        XCTAssertNil(with.attachments?.first?.dataBase64)
    }
}
