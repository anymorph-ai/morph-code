import XCTest
@testable import MorphCore

final class MorphFileViewerSupportTests: XCTestCase {
    func testOnlyMutableCodeSourcesSkipTheByteCache() {
        for source in ["plot.png", "/v1/code/files/raw?path=plot.png", "/v1/code/artifacts/id/content", "https://other.test/plot.png"] {
            XCTAssertTrue(MorphFileViewerSupport.requiresFreshData(source), source)
        }
        for source in ["data:image/png;base64,ABCD", "/v1/code/uploads/id", "/v1/code/artifacts/id/metadata"] {
            XCTAssertFalse(MorphFileViewerSupport.requiresFreshData(source), source)
        }
    }
    func testMutableWorkspaceFilesNeverReuseBytesByPath() {
        for source in [".worktrees/preview/consent.png", "/tmp/consent.png", "file:///tmp/consent.png",
                       "~/consent.png", "/v1/code/files/raw?path=consent.png",
                       "https://morph.test/v1/mac/v1/code/files/raw?path=consent.png"] {
            XCTAssertTrue(MorphFileViewerSupport.isWorkspaceFile(source), source)
        }
        for source in ["/v1/code/artifacts/art-1/content", "https://example.org/badge.png", "/v1/chat/files/1"] {
            XCTAssertFalse(MorphFileViewerSupport.isWorkspaceFile(source), source)
        }
    }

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
        for name in ["macro.xlsm", "template.dotx", "deck.ppsx", "contract.docm", "보고서.hwp", "보고서.hwpx", "mail.eml"] {
            XCTAssertEqual(MorphFileViewerSupport.classify(name: name, path: nil, mimeType: nil), .quickLook, name)
        }
        XCTAssertEqual(
            MorphFileViewerSupport.classify(name: "contract.docx", path: nil, mimeType: "application/octet-stream"),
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
                worktreePath: "/Users/dev/project/morph/.worktrees/a",
                workspacePath: "/Users/dev/project/morph",
                homeDirectory: "/Users/dev"
            ),
            ["/Users/dev/project/docs-repo/decks/service/general/[KR] Service Deck.pdf"]
        )

        XCTAssertEqual(
            MorphFileViewerSupport.localCandidatePaths(
                source: "~/Downloads/deck.pdf",
                worktreePath: nil,
                workspacePath: "/Users/dev/project/morph",
                homeDirectory: "/Users/dev"
            ),
            ["/Users/dev/Downloads/deck.pdf"]
        )

        XCTAssertEqual(
            MorphFileViewerSupport.localCandidatePaths(
                source: "./decks/service/general/[KR] Service Deck.pdf",
                worktreePath: "/Users/dev/project/docs-repo/.worktrees/wt1",
                workspacePath: "/Users/dev/project/docs-repo",
                homeDirectory: "/Users/dev"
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
                workspacePath: "/Users/dev/project/morph",
                homeDirectory: "/Users/dev"
            ),
            ["/Users/dev/project/docs-repo/decks/service/general/[KR] Service Deck.pdf"]
        )

        XCTAssertEqual(
            MorphFileViewerSupport.localCandidatePaths(
                source: "/v1/code/artifacts/art-1/content",
                worktreePath: nil,
                workspacePath: "/Users/dev/project/morph",
                homeDirectory: "/Users/dev"
            ),
            []
        )

        XCTAssertEqual(
            MorphFileViewerSupport.localCandidatePaths(
                source: "https://example.com/a.pdf",
                worktreePath: nil,
                workspacePath: "/Users/dev/project/morph",
                homeDirectory: "/Users/dev"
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

        let lineURL = URL(string: "file:///Users/dev/project/morph/apple/Apps/Shared/MorphPreview.swift#L42-L60")!
        let parsedLine = MorphFileViewerSupport.parseFileURL(lineURL)
        XCTAssertEqual(parsedLine?.path, "/Users/dev/project/morph/apple/Apps/Shared/MorphPreview.swift")
        XCTAssertEqual(parsedLine?.line, 42)
    }

    func testImmutableMediaGitHubURLAndPreviewOriginalRewriting() {
        // Versioned artifact URLs and commit-SHA GitHub URLs are immutable & cacheable.
        XCTAssertTrue(MorphFileViewerSupport.isImmutableCodeMediaSource("/v1/code/artifacts/cart-1/content?v=ce1291c54866d911"))
        XCTAssertFalse(MorphFileViewerSupport.requiresFreshData("/v1/code/artifacts/cart-1/content?v=ce1291c54866d911"))
        XCTAssertFalse(MorphFileViewerSupport.isImmutableCodeMediaSource("/v1/code/artifacts/cart-1/content"))
        XCTAssertTrue(MorphFileViewerSupport.requiresFreshData("/v1/code/artifacts/cart-1/content"))

        let shaGH = "https://github.com/example-org/sample-app/blob/96878c9/apps/macos/Preview/ProfileHome/before.webp?raw=true"
        let branchGH = "https://github.com/example-org/sample-app/blob/main/apps/macos/Preview/ProfileHome/before.webp?raw=true"
        let rawGH = "https://raw.githubusercontent.com/example-org/sample-app/refs/heads/main/apps/macos/Preview/before.png"
        XCTAssertTrue(MorphFileViewerSupport.isGitHubRepoFileURL(shaGH))
        XCTAssertTrue(MorphFileViewerSupport.isGitHubRepoFileURL(branchGH))
        XCTAssertTrue(MorphFileViewerSupport.isGitHubRepoFileURL(rawGH))
        XCTAssertFalse(MorphFileViewerSupport.isGitHubRepoFileURL("https://github.com/example-org/sample-app/pull/101"))

        XCTAssertTrue(MorphFileViewerSupport.isImmutableGitHubCommitURL(shaGH))
        XCTAssertFalse(MorphFileViewerSupport.requiresFreshData(shaGH))
        XCTAssertFalse(MorphFileViewerSupport.isImmutableGitHubCommitURL(branchGH))
        XCTAssertTrue(MorphFileViewerSupport.requiresFreshData(branchGH))

        XCTAssertEqual(
            MorphFileViewerSupport.gitHubRepoFileRelPath(shaGH),
            "apps/macos/Preview/ProfileHome/before.webp"
        )
        XCTAssertEqual(
            MorphFileViewerSupport.originalMediaSource(for: "/v1/code/artifacts/cart-1/content?v=abc123"),
            "/v1/code/artifacts/cart-1/content?v=abc123&full=1"
        )
        XCTAssertEqual(
            MorphFileViewerSupport.originalMediaSource(for: "/v1/code/files/raw?projectId=p1&path=a.png&w=1600"),
            "/v1/code/files/raw?projectId=p1&path=a.png"
        )
        XCTAssertEqual(
            MorphFileViewerSupport.previewAPIPath(for: "/v1/code/files/raw?projectId=p1&path=shot.png", maxWidth: 1600),
            "/v1/code/files/raw?projectId=p1&path=shot.png&w=1600"
        )
        // Non-image files do not receive `?w=`.
        XCTAssertEqual(
            MorphFileViewerSupport.previewAPIPath(for: "/v1/code/files/raw?projectId=p1&path=README.md", maxWidth: 1600),
            "/v1/code/files/raw?projectId=p1&path=README.md"
        )
    }

    func testDecodedLinkPathRecoversMixedPercentEncodedMarkdownLinks() {
        // Markdown links that mix percent escapes with raw Korean text are re-encoded by
        // URL(string:), so one removingPercentEncoding pass still leaves %5B / %20 behind.
        let mixed = "team-brain/customers/lg-cns/sales/drafts/261215-visual-v2/%5B261215%20LG%20CNS%5D%20LG전자%20해외영업본부%20GEO%20제안서%20백업자료%20v2.pdf"
        let url = URL(string: mixed)!
        XCTAssertEqual(
            MorphFileViewerSupport.decodedLinkPath(url.absoluteString),
            "team-brain/customers/lg-cns/sales/drafts/261215-visual-v2/[261215 LG CNS] LG전자 해외영업본부 GEO 제안서 백업자료 v2.pdf"
        )

        XCTAssertEqual(
            MorphFileViewerSupport.decodedLinkPath("decks/service/general/%5BKR%5D%20Service%20Deck.pdf"),
            "decks/service/general/[KR] Service Deck.pdf"
        )
        XCTAssertEqual(MorphFileViewerSupport.decodedLinkPath("Apple/README.md"), "Apple/README.md")
        XCTAssertEqual(MorphFileViewerSupport.decodedLinkPath("reports/100%25.pdf"), "reports/100%.pdf")
    }

    func testLocalCandidatePathsAddsPercentDecodedVariants() {
        let mixed = "team-brain/customers/lg-cns/sales/drafts/261215-visual-v2/%5B261215%20LG%20CNS%5D%20LG전자%20해외영업본부%20GEO%20제안서%20백업자료%20v2.pdf"
        let decoded = "team-brain/customers/lg-cns/sales/drafts/261215-visual-v2/[261215 LG CNS] LG전자 해외영업본부 GEO 제안서 백업자료 v2.pdf"
        XCTAssertEqual(
            MorphFileViewerSupport.localCandidatePaths(
                source: mixed,
                worktreePath: "/Users/dev/project/docs-repo/.worktrees/gtm221-visual",
                workspacePath: "/Users/dev/project/docs-repo"
            ),
            [
                "/Users/dev/project/docs-repo/.worktrees/gtm221-visual/" + mixed,
                "/Users/dev/project/docs-repo/" + mixed,
                "/Users/dev/project/docs-repo/.worktrees/gtm221-visual/" + decoded,
                "/Users/dev/project/docs-repo/" + decoded,
            ]
        )
    }

    func testExistingLocalPathDistinguishesFoldersFilesAndMissingPaths() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MorphFileViewerSupportTests-\(UUID().uuidString)", isDirectory: true)
        let folder = root.appendingPathComponent(
            "docs-files/team(ko)/records/sample/2026-12 review",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = folder.appendingPathComponent("sample-document.pdf")
        try Data("%PDF-1.7".utf8).write(to: file)

        let relativeFolder = MorphFileViewerSupport.existingLocalPath(
            source: "docs-files/team(ko)/records/sample/2026-12 review",
            worktreePath: nil,
            workspacePath: root.path
        )
        XCTAssertEqual(relativeFolder?.path, folder.path)
        XCTAssertEqual(relativeFolder?.isDirectory, true)

        let fileURL = URL(fileURLWithPath: file.path).absoluteString
        let resolvedFile = MorphFileViewerSupport.existingLocalPath(
            source: fileURL,
            worktreePath: nil,
            workspacePath: nil
        )
        XCTAssertEqual(resolvedFile?.path, file.path)
        XCTAssertEqual(resolvedFile?.isDirectory, false)

        let folderURL = URL(fileURLWithPath: folder.path, isDirectory: true).absoluteString
        let resolvedFolder = MorphFileViewerSupport.existingLocalPath(
            source: folderURL,
            worktreePath: nil,
            workspacePath: nil
        )
        XCTAssertEqual(resolvedFolder?.path, folder.path)
        XCTAssertEqual(resolvedFolder?.isDirectory, true)

        let folderFirst = [folder.path, file.path]
        XCTAssertEqual(
            MorphFileViewerSupport.existingLocalPath(among: folderFirst, matchingDirectory: false)?.path,
            file.path
        )
        XCTAssertEqual(
            MorphFileViewerSupport.existingLocalPath(among: [file.path, folder.path], matchingDirectory: true)?.path,
            folder.path
        )

        XCTAssertNil(
            MorphFileViewerSupport.existingLocalPath(
                source: "docs-files/missing",
                worktreePath: nil,
                workspacePath: root.path
            )
        )
    }
}
