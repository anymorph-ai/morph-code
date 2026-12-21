import Foundation
import XCTest
@testable import MorphCore

final class MorphFileLinkTests: XCTestCase {
    func testURLAndLocationRoundTripAcrossFileFormats() throws {
        let morphURL = try XCTUnwrap(MorphFileLink.url(
            path: "apps/executor/internal/googlefallback/timers.go",
            line: 1221
        ))
        XCTAssertEqual(morphURL.scheme, MorphFileLink.scheme)
        let morphLoc = try XCTUnwrap(MorphFileLink.location(from: morphURL))
        XCTAssertEqual(morphLoc.path, "apps/executor/internal/googlefallback/timers.go")
        XCTAssertEqual(morphLoc.line, 1221)

        let relURL = try XCTUnwrap(URL(string: "apps/executor/internal/googlefallback/timers.go:1221"))
        let relLoc = try XCTUnwrap(MorphFileLink.location(from: relURL))
        XCTAssertEqual(relLoc.path, "apps/executor/internal/googlefallback/timers.go")
        XCTAssertEqual(relLoc.line, 1221)

        let bareWithLine = try XCTUnwrap(URL(string: "timers.go:1221"))
        let bareWithLineLoc = try XCTUnwrap(MorphFileLink.location(from: bareWithLine))
        XCTAssertEqual(bareWithLineLoc.path, "timers.go")
        XCTAssertEqual(bareWithLineLoc.line, 1221)

        let bareNoLine = try XCTUnwrap(URL(string: "timers.go"))
        let bareNoLineLoc = try XCTUnwrap(MorphFileLink.location(from: bareNoLine))
        XCTAssertEqual(bareNoLineLoc.path, "timers.go")
        XCTAssertNil(bareNoLineLoc.line)

        let absWithCol = try XCTUnwrap(URL(string: "/Users/dev/repo/timers.go:1221:7"))
        let absWithColLoc = try XCTUnwrap(MorphFileLink.location(from: absWithCol))
        XCTAssertEqual(absWithColLoc.path, "/Users/dev/repo/timers.go")
        XCTAssertEqual(absWithColLoc.line, 1221)

        let fileScheme = try XCTUnwrap(URL(string: "file:///Users/dev/repo/timers.go#L1221"))
        let fileSchemeLoc = try XCTUnwrap(MorphFileLink.location(from: fileScheme))
        XCTAssertEqual(fileSchemeLoc.path, "/Users/dev/repo/timers.go")
        XCTAssertEqual(fileSchemeLoc.line, 1221)

        let hashLine = try XCTUnwrap(URL(string: "README.md#L42"))
        let hashLineLoc = try XCTUnwrap(MorphFileLink.location(from: hashLine))
        XCTAssertEqual(hashLineLoc.path, "README.md")
        XCTAssertEqual(hashLineLoc.line, 42)
    }

    func testNonFileURLsReturnNilLocation() throws {
        let nonFiles = [
            "https://example.com/apps/timers.go",
            "http://localhost:3000/file.ts:10",
            "mailto:dev@example.com",
            "morph://space/Core/Strategy.md",
            "morph://code/thread/t1",
            "#heading",
            "?query=1",
        ]
        for raw in nonFiles {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertNil(MorphFileLink.location(from: url), "Expected nil location for \(raw)")
        }
    }

    func testInlineCodeReferenceRequiresFolderOrLine() {
        let folderRef = MorphFileLink.reference("apps/executor/internal/googlefallback/timers.go")
        XCTAssertEqual(folderRef?.path, "apps/executor/internal/googlefallback/timers.go")
        XCTAssertNil(folderRef?.line)

        let folderLineRef = MorphFileLink.reference("apps/executor/internal/googlefallback/timers.go:1221")
        XCTAssertEqual(folderLineRef?.path, "apps/executor/internal/googlefallback/timers.go")
        XCTAssertEqual(folderLineRef?.line, 1221)

        let bareLineRef = MorphFileLink.reference("timers.go:1221")
        XCTAssertEqual(bareLineRef?.path, "timers.go")
        XCTAssertEqual(bareLineRef?.line, 1221)

        XCTAssertNil(MorphFileLink.reference("timers.go"))
        XCTAssertNil(MorphFileLink.reference("node.js"))
        XCTAssertNil(MorphFileLink.reference("solverMiss"))
    }

    func testMarkdownDestinationFormatsCleanlyAndEscapesSpacesAndParens() throws {
        let normal = try XCTUnwrap(MorphFileLink.url(
            path: "apps/executor/internal/googlefallback/timers.go",
            line: 1221
        ))
        XCTAssertEqual(
            MorphFileLink.markdownDestination(for: normal),
            "apps/executor/internal/googlefallback/timers.go:1221"
        )

        let spaced = try XCTUnwrap(MorphFileLink.url(
            path: "decks/Service Deck (v2).pdf",
            line: 3
        ))
        let destination = MorphFileLink.markdownDestination(for: spaced)
        XCTAssertEqual(destination, "decks/Service%20Deck%20%28v2%29.pdf:3")

        // Round-trip through CommonMark inline parsing (as CodeQuote.displayText uses).
        let parsed = try XCTUnwrap(MorphMarkdownLayout.parseInlineAttributedString("[Service Deck](\(destination))"))
        let link = try XCTUnwrap(parsed.runs.compactMap(\.link).first)
        let roundTripped = try XCTUnwrap(MorphFileLink.location(from: link))
        XCTAssertEqual(roundTripped.path, "decks/Service Deck (v2).pdf")
        XCTAssertEqual(roundTripped.line, 3)

        let web = try XCTUnwrap(URL(string: "https://example.com/a?b=1"))
        XCTAssertEqual(MorphFileLink.markdownDestination(for: web), "https://example.com/a?b=1")

        let space = try XCTUnwrap(URL(string: "morph://space/Core/Strategy.md"))
        XCTAssertEqual(MorphFileLink.markdownDestination(for: space), "morph://space/Core/Strategy.md")
    }

    func testResolveLinkRoutesFilesSpaceAndNeverLeaksSchemelessURLsToSystem() throws {
        let fileURL = try XCTUnwrap(URL(string: "apps/executor/internal/googlefallback/timers.go:1221"))
        XCTAssertEqual(
            MorphFileLink.resolveLink(fileURL, canOpenSpace: true, canOpenFile: true),
            .file(path: "apps/executor/internal/googlefallback/timers.go", line: 1221)
        )
        XCTAssertEqual(
            MorphFileLink.resolveLink(fileURL, canOpenSpace: true, canOpenFile: false),
            .discard,
            "Unopenable file links must be discarded rather than forwarded to Finder (-50)"
        )

        let bareLineURL = try XCTUnwrap(URL(string: "timers.go:1221"))
        XCTAssertEqual(
            MorphFileLink.resolveLink(bareLineURL, canOpenSpace: false, canOpenFile: true),
            .file(path: "timers.go", line: 1221)
        )
        XCTAssertEqual(
            MorphFileLink.resolveLink(bareLineURL, canOpenSpace: false, canOpenFile: false),
            .discard
        )

        let malformedMorphFile = try XCTUnwrap(URL(string: "morph-file://open"))
        XCTAssertEqual(
            MorphFileLink.resolveLink(malformedMorphFile, canOpenSpace: true, canOpenFile: true),
            .discard
        )

        let anchor = try XCTUnwrap(URL(string: "#heading"))
        XCTAssertEqual(
            MorphFileLink.resolveLink(anchor, canOpenSpace: true, canOpenFile: true),
            .discard,
            "Schemeless fragment URLs must not reach system openURL"
        )

        let webURL = try XCTUnwrap(URL(string: "https://github.com/anymorph-ai/morph-code"))
        XCTAssertEqual(
            MorphFileLink.resolveLink(webURL, canOpenSpace: true, canOpenFile: true),
            .system
        )

        let threadURL = try XCTUnwrap(URL(string: "morph://code/thread/t1"))
        XCTAssertEqual(
            MorphFileLink.resolveLink(threadURL, canOpenSpace: true, canOpenFile: true),
            .system
        )
    }

    func testCodeQuoteDisplayAttributedTextPreservesLinksAndLinkifiesInlineCodeFileRefs() throws {
        let quote = CodeQuote(
            text: """
            1. `serpExits` 출구 가중치의 `solverMiss` 맹점 수정
            - 현재 [timers.go](apps/executor/internal/googlefallback/timers.go:1221)와 [verifier.go](apps/executor/internal/googlefallback/verifier.go:95)에서 실패 기록
            - 참고 `apps/executor/internal/googlefallback/handler.go:42` 및 `timers.go:100`
            """
        )

        let unlinked = quote.displayAttributedText(linkFiles: false)
        let unlinkedURLs = unlinked.runs.compactMap(\.link)
        XCTAssertEqual(unlinkedURLs.count, 2, "Only explicit Markdown links exist when linkFiles is false")

        let linked = quote.displayAttributedText(linkFiles: true)
        let resolvedLocations = linked.runs.compactMap(\.link).compactMap { MorphFileLink.location(from: $0) }
        XCTAssertEqual(resolvedLocations.count, 4)
        XCTAssertEqual(resolvedLocations[0].path, "apps/executor/internal/googlefallback/timers.go")
        XCTAssertEqual(resolvedLocations[0].line, 1221)
        XCTAssertEqual(resolvedLocations[1].path, "apps/executor/internal/googlefallback/verifier.go")
        XCTAssertEqual(resolvedLocations[1].line, 95)
        XCTAssertEqual(resolvedLocations[2].path, "apps/executor/internal/googlefallback/handler.go")
        XCTAssertEqual(resolvedLocations[2].line, 42)
        XCTAssertEqual(resolvedLocations[3].path, "timers.go")
        XCTAssertEqual(resolvedLocations[3].line, 100)

        // Plain inline code tokens like `serpExits` and `solverMiss` must remain unlinked.
        let linkedTexts = linked.runs.compactMap { run -> String? in
            guard run.link != nil else { return nil }
            return String(linked[run.range].characters)
        }
        XCTAssertEqual(linkedTexts, [
            "timers.go",
            "verifier.go",
            "apps/executor/internal/googlefallback/handler.go:42",
            "timers.go:100",
        ])
    }
}
