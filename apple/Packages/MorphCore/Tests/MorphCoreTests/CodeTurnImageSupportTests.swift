import XCTest
@testable import MorphCore

final class CodeTurnImageSupportTests: XCTestCase {
    func testDoesNotSuppressArtifactCardForPlainLinksOrParentheticalMentions() {
        let md = """
        이미지를 저장했습니다: [chart.png](file:///Users/aaron/work/out/chart.png)
        참고 파일 (chart.png) 도 확인해 주세요.
        """
        XCTAssertFalse(
            CodeTurnImageSupport.isImageBlockEmbeddedInMarkdown(
                filePath: "/Users/aaron/work/out/chart.png",
                imageUrl: "/v1/code/artifacts/art-1/content",
                markdown: md
            )
        )
    }

    func testDeduplicatesMarkdownAndHTMLImagesIncludingEncodedAndRelativePaths() {
        let filePath = "/Users/aaron/work/assets/스크린샷 1.png"

        XCTAssertTrue(
            CodeTurnImageSupport.isImageBlockEmbeddedInMarkdown(
                filePath: filePath,
                imageUrl: "/v1/code/artifacts/art-1/content",
                markdown: "결과:\n![Shot](file:///Users/aaron/work/assets/%EC%8A%A4%ED%81%AC%EB%A6%B0%EC%83%B7%201.png)"
            )
        )

        XCTAssertTrue(
            CodeTurnImageSupport.isImageBlockEmbeddedInMarkdown(
                filePath: filePath,
                imageUrl: "/v1/code/artifacts/art-1/content",
                markdown: "![Shot](<./assets/스크린샷 1.png> \"caption\")"
            )
        )

        XCTAssertTrue(
            CodeTurnImageSupport.isImageBlockEmbeddedInMarkdown(
                filePath: filePath,
                imageUrl: "/v1/code/artifacts/art-1/content",
                markdown: #"<img src="assets/스크린샷 1.png" alt="Shot" />"#
            )
        )

        XCTAssertTrue(
            CodeTurnImageSupport.isImageBlockEmbeddedInMarkdown(
                filePath: filePath,
                imageUrl: "/v1/code/artifacts/art-1/content",
                markdown: "![Shot](/v1/code/artifacts/art-1/content)"
            )
        )
    }

    func testDoesNotMatchDifferentSubdirectoryImageWithSameBasename() {
        XCTAssertFalse(
            CodeTurnImageSupport.isImageBlockEmbeddedInMarkdown(
                filePath: "/Users/aaron/work/after/screen.png",
                imageUrl: "/v1/code/artifacts/art-2/content",
                markdown: "![Before](before/screen.png)"
            )
        )
    }

    func testImageSourceResolvesPriorityAndFiltersNonImages() {
        let withAll = makeBlock(
            id: "b1",
            kind: "artifact",
            artifactId: "art-1",
            artifactKind: "image",
            mimeType: "image/png",
            filePath: "/tmp/shot.png",
            imageUrl: "https://example.com/shot.png"
        )
        XCTAssertTrue(CodeTurnImageSupport.isImageBlock(withAll))
        XCTAssertEqual(CodeTurnImageSupport.imageSource(for: withAll), "https://example.com/shot.png")

        let withArtifactId = makeBlock(
            id: "b2",
            kind: "artifact",
            artifactId: "art-2",
            artifactKind: "image",
            filePath: "/tmp/shot.png"
        )
        XCTAssertEqual(CodeTurnImageSupport.imageSource(for: withArtifactId), "/v1/code/artifacts/art-2/content")

        let withFilePathOnly = makeBlock(
            id: "b3",
            kind: "artifact",
            mimeType: "IMAGE/WEBP",
            filePath: "/tmp/shot.webp"
        )
        XCTAssertTrue(CodeTurnImageSupport.isImageBlock(withFilePathOnly))
        XCTAssertEqual(CodeTurnImageSupport.imageSource(for: withFilePathOnly), "/tmp/shot.webp")

        let sourcelessImage = makeBlock(
            id: "b4",
            kind: "image",
            filePath: "   "
        )
        XCTAssertTrue(CodeTurnImageSupport.isImageBlock(sourcelessImage))
        XCTAssertNil(CodeTurnImageSupport.imageSource(for: sourcelessImage))

        let document = makeBlock(
            id: "b5",
            kind: "artifact",
            artifactKind: "file",
            mimeType: "text/markdown",
            filePath: "/tmp/report.md"
        )
        XCTAssertFalse(CodeTurnImageSupport.isImageBlock(document))
        XCTAssertNil(CodeTurnImageSupport.imageSource(for: document))
    }

    func testGroupCardBlocksMergesConsecutiveRenderableImagesAndPreservesOrder() {
        let img1 = makeBlock(id: "img-1", kind: "artifact", artifactKind: "image", filePath: "/tmp/1.png")
        let img2 = makeBlock(id: "img-2", kind: "image", imageUrl: "/v1/code/artifacts/a2/content")
        let doc = makeBlock(id: "doc-1", kind: "artifact", artifactKind: "file", mimeType: "text/markdown", filePath: "/tmp/doc.md")
        let sourcelessImg = makeBlock(id: "img-empty", kind: "artifact", artifactKind: "image")
        let img3 = makeBlock(id: "img-3", kind: "artifact", mimeType: "image/jpeg", filePath: "/tmp/3.jpg")
        let approval = makeBlock(id: "apr-1", kind: "local_approval")

        let groups = CodeTurnImageSupport.groupCardBlocks([img1, img2, doc, sourcelessImg, img3, approval])
        XCTAssertEqual(groups, [
            .images([img1, img2]),
            .block(doc),
            .block(sourcelessImg),
            .images([img3]),
            .block(approval),
        ])
    }

    func testMarkdownImageHintsResolveSnapshotURLDimensionsAndGitHubDedup() {
        let ghURL = "https://github.com/example-org/sample-app/blob/96878c9/apps/macos/Preview/ProfileHome/before.webp?raw=true"
        let md = """
        ![Before](\(ghURL))
        ![Local](apps/macos/Preview/ProfileHome/after.webp)
        """
        let blk1 = CodeTurnBlock(
            id: "b1",
            kind: "artifact",
            artifactId: "cart-1",
            artifactKind: "image",
            mimeType: "image/webp",
            filePath: "/Users/dev/project/sample-app/apps/macos/Preview/ProfileHome/before.webp",
            imageUrl: "/v1/code/artifacts/cart-1/content?v=hash1",
            sourceUrl: ghURL,
            imageWidth: 2400,
            imageHeight: 1500
        )
        let blk2 = CodeTurnBlock(
            id: "b2",
            kind: "artifact",
            artifactId: "cart-2",
            artifactKind: "image",
            mimeType: "image/webp",
            filePath: "/Users/dev/project/sample-app/apps/macos/Preview/ProfileHome/after.webp",
            imageUrl: "/v1/code/artifacts/cart-2/content?v=hash2",
            imageWidth: 2400,
            imageHeight: 1500
        )

        let hints = CodeTurnImageSupport.markdownImageHints(for: md, blocks: [blk1, blk2])
        XCTAssertEqual(
            hints[ghURL],
            CodeTurnImageSupport.MarkdownImageHint(
                preferredSource: "/v1/code/artifacts/cart-1/content?v=hash1",
                pixelWidth: 2400,
                pixelHeight: 1500
            )
        )
        XCTAssertEqual(
            hints["apps/macos/Preview/ProfileHome/after.webp"],
            CodeTurnImageSupport.MarkdownImageHint(
                preferredSource: "/v1/code/artifacts/cart-2/content?v=hash2",
                pixelWidth: 2400,
                pixelHeight: 1500
            )
        )
        XCTAssertTrue(
            CodeTurnImageSupport.isImageBlockEmbeddedInMarkdown(
                filePath: blk1.filePath,
                imageUrl: blk1.imageUrl,
                sourceUrl: blk1.sourceUrl,
                markdown: md
            )
        )
    }

    func testIgnoresImageSyntaxInsideInlineCodeFencedCodeAndEscapes() {
        let md = """
        예시 코드: `<img src="assets/shot.png" />` 및 `![Shot](assets/shot.png)` 그리고 `` `![Shot2](assets/shot.png)` ``
        이스케이프: \\<img src="assets/shot.png" /> \\![Shot](assets/shot.png)

        ```html
        <img src="assets/shot.png" alt="Fenced" />
        ```

        ~~~markdown
        ![Fenced](assets/shot.png)
        ~~~
        """

        XCTAssertEqual(CodeTurnImageSupport.extractMarkdownImageTargets(from: md), [])
        XCTAssertFalse(
            CodeTurnImageSupport.isImageBlockEmbeddedInMarkdown(
                filePath: "/Users/aaron/work/assets/shot.png",
                imageUrl: "/v1/code/artifacts/art-1/content",
                markdown: md
            )
        )

        // Real image with inline code inside alt text must still be detected
        let mixed = """
        코드 `<img src="assets/ignored.png">` 대신 실제 결과:
        ![`logo` preview](assets/real.png)
        """
        XCTAssertEqual(CodeTurnImageSupport.extractMarkdownImageTargets(from: mixed), ["assets/real.png"])
    }

    private func makeBlock(
        id: String,
        kind: String,
        artifactId: String? = nil,
        artifactKind: String? = nil,
        mimeType: String? = nil,
        filePath: String? = nil,
        imageUrl: String? = nil
    ) -> CodeTurnBlock {
        CodeTurnBlock(
            id: id,
            kind: kind,
            artifactId: artifactId,
            artifactKind: artifactKind,
            mimeType: mimeType,
            filePath: filePath,
            imageUrl: imageUrl
        )
    }
}
