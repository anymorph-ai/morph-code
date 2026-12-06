import XCTest
@testable import MorphCore

final class MorphFileViewerSupportTests: XCTestCase {
    func testClassifiesCommonFileTypesByExtensionAndMime() {
        XCTAssertEqual(
            MorphFileViewerSupport.classify(name: "[KR] Service Deck.pdf", path: "decks/service/general/[KR] Service Deck.pdf", mimeType: nil),
            .pdf
        )
        XCTAssertEqual(
            MorphFileViewerSupport.classify(name: "download", path: nil, mimeType: "application/pdf"),
            .pdf
        )
        XCTAssertEqual(
            MorphFileViewerSupport.classify(name: "kr_deck_grid.png", path: "/tmp/kr_deck_grid.png", mimeType: nil),
            .image
        )
        XCTAssertEqual(
            MorphFileViewerSupport.classify(name: "photo.HEIC", path: nil, mimeType: nil),
            .image
        )
        XCTAssertEqual(
            MorphFileViewerSupport.classify(name: "diagram.svg", path: nil, mimeType: "image/svg+xml"),
            .svg
        )
        XCTAssertEqual(
            MorphFileViewerSupport.classify(name: "report.html", path: nil, mimeType: nil),
            .html
        )
        XCTAssertEqual(
            MorphFileViewerSupport.classify(name: "README.md", path: nil, mimeType: nil),
            .markdown
        )
        XCTAssertEqual(
            MorphFileViewerSupport.classify(name: "proposal.docx", path: nil, mimeType: nil),
            .quickLook
        )
        XCTAssertEqual(
            MorphFileViewerSupport.classify(name: "pricing.xlsx", path: nil, mimeType: nil),
            .quickLook
        )
        XCTAssertEqual(
            MorphFileViewerSupport.classify(name: "pitch.pptx", path: nil, mimeType: nil),
            .quickLook
        )
        XCTAssertEqual(
            MorphFileViewerSupport.classify(name: "demo.mp4", path: nil, mimeType: nil),
            .quickLook
        )
        XCTAssertEqual(
            MorphFileViewerSupport.classify(name: "server.go", path: "morphcode/internal/server/server.go", mimeType: nil),
            .codeOrText
        )
        XCTAssertEqual(
            MorphFileViewerSupport.classify(name: "Makefile", path: "Makefile", mimeType: nil),
            .codeOrText
        )
        XCTAssertEqual(
            MorphFileViewerSupport.classify(name: "archive.zip", path: "dist/archive.zip", mimeType: nil),
            .binary
        )
        XCTAssertEqual(
            MorphFileViewerSupport.classify(name: "unknown_file", path: "unknown_file", mimeType: nil),
            .binary
        )
        XCTAssertEqual(
            MorphFileViewerSupport.classify(name: "notes", path: nil, mimeType: nil, hasInlineText: true),
            .codeOrText
        )
    }

    func testRefineKindSniffsMagicBytesAndUTF8Text() {
        let pdfData = Data("%PDF-1.7\n...".utf8)
        XCTAssertEqual(MorphFileViewerSupport.refineKind(.binary, data: pdfData), .pdf)
        XCTAssertEqual(MorphFileViewerSupport.refineKind(.codeOrText, data: pdfData), .pdf)

        let pngData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00])
        XCTAssertEqual(MorphFileViewerSupport.refineKind(.binary, data: pngData), .image)

        let jpegData = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        XCTAssertEqual(MorphFileViewerSupport.refineKind(.binary, data: jpegData), .image)

        let webpData = Data("RIFF\u{00}\u{00}\u{00}\u{00}WEBP".utf8)
        XCTAssertEqual(MorphFileViewerSupport.refineKind(.binary, data: webpData), .image)

        let plainText = Data("hello world\nline 2\n".utf8)
        XCTAssertEqual(MorphFileViewerSupport.refineKind(.binary, data: plainText), .codeOrText)

        let rawBinary = Data([0x00, 0x01, 0x02, 0xFF, 0xFE, 0x80])
        XCTAssertEqual(MorphFileViewerSupport.refineKind(.codeOrText, data: rawBinary), .binary)
        XCTAssertEqual(MorphFileViewerSupport.refineKind(.quickLook, data: rawBinary), .quickLook)
    }

    func testLocalCandidatePathsHandlesAbsoluteTildeWorktreeAndFileURL() {
        XCTAssertEqual(
            MorphFileViewerSupport.localCandidatePaths(
                source: "/Users/dev/project/docs-repo/decks/service/general/[KR] Service Deck.pdf",
                worktreePath: "/Users/tachyon/project/morph/.worktrees/a",
                workspacePath: "/Users/tachyon/project/morph",
                homeDirectory: "/Users/tachyon"
            ),
            ["/Users/dev/project/docs-repo/decks/service/general/[KR] Service Deck.pdf"]
        )

        XCTAssertEqual(
            MorphFileViewerSupport.localCandidatePaths(
                source: "~/Downloads/deck.pdf",
                worktreePath: nil,
                workspacePath: "/Users/tachyon/project/morph",
                homeDirectory: "/Users/tachyon"
            ),
            ["/Users/tachyon/Downloads/deck.pdf"]
        )

        XCTAssertEqual(
            MorphFileViewerSupport.localCandidatePaths(
                source: "./decks/service/general/[KR] Service Deck.pdf",
                worktreePath: "/Users/dev/project/docs-repo/.worktrees/wt1",
                workspacePath: "/Users/dev/project/docs-repo",
                homeDirectory: "/Users/tachyon"
            ),
            [
                "/Users/dev/project/docs-repo/.worktrees/wt1/decks/service/general/[KR] Service Deck.pdf",
                "/Users/dev/project/docs-repo/decks/service/general/[KR] Service Deck.pdf",
            ]
        )

        XCTAssertEqual(
            MorphFileViewerSupport.localCandidatePaths(
                source: "file:///Users/dev/project/docs-repo/decks/service/general/%5BKR%5D%20Service%20Deck.pdf#page=2",
                worktreePath: nil,
                workspacePath: "/Users/tachyon/project/morph",
                homeDirectory: "/Users/tachyon"
            ),
            ["/Users/dev/project/docs-repo/decks/service/general/[KR] Service Deck.pdf"]
        )

        XCTAssertEqual(
            MorphFileViewerSupport.localCandidatePaths(
                source: "/v1/code/artifacts/art-1/content",
                worktreePath: nil,
                workspacePath: "/Users/tachyon/project/morph",
                homeDirectory: "/Users/tachyon"
            ),
            []
        )

        XCTAssertEqual(
            MorphFileViewerSupport.localCandidatePaths(
                source: "https://example.com/a.pdf",
                worktreePath: nil,
                workspacePath: "/Users/tachyon/project/morph",
                homeDirectory: "/Users/tachyon"
            ),
            []
        )
    }

    func testParseFileURLPreservesBracketsSpacesAndIgnoresNonLineFragments() {
        let deckURL = URL(string: "file:///Users/dev/project/docs-repo/decks/service/general/%5BKR%5D%20Service%20Deck.pdf")!
        let parsedDeck = MorphFileViewerSupport.parseFileURL(deckURL)
        XCTAssertEqual(parsedDeck?.path, "/Users/dev/project/docs-repo/decks/service/general/[KR] Service Deck.pdf")
        XCTAssertNil(parsedDeck?.line)

        let pagedDeckURL = URL(string: "file:///Users/dev/project/docs-repo/decks/%5BKR%5D%20Service%20Deck.pdf#page=5")!
        let parsedPaged = MorphFileViewerSupport.parseFileURL(pagedDeckURL)
        XCTAssertEqual(parsedPaged?.path, "/Users/dev/project/docs-repo/decks/[KR] Service Deck.pdf")
        XCTAssertNil(parsedPaged?.line)

        let lineURL = URL(string: "file:///Users/tachyon/project/morph/apple/Apps/Shared/MorphPreview.swift#L42-L60")!
        let parsedLine = MorphFileViewerSupport.parseFileURL(lineURL)
        XCTAssertEqual(parsedLine?.path, "/Users/tachyon/project/morph/apple/Apps/Shared/MorphPreview.swift")
        XCTAssertEqual(parsedLine?.line, 42)
    }
}
