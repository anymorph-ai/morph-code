import XCTest
@testable import MorphCore

final class TerminalScreenAdvancedTests: XCTestCase {
    private let esc = "\u{1B}"

    // MARK: - OSC 8 hyperlinks

    func testOSC8HyperlinkEndedByBELMarksItsCellsAndEmptyURIEndsIt() {
        var screen = TerminalScreen(columns: 40, rows: 5)
        screen.write("\(esc)]8;;https://example.com\u{07}link\(esc)]8;;\u{07} plain")
        XCTAssertEqual(screen.text, "link plain")
        XCTAssertEqual(screen.styledLines()[0].spans, [
            TerminalStyledSpan(text: "link", style: .default, hyperlink: "https://example.com"),
            TerminalStyledSpan(text: " plain", style: .default),
        ])
    }

    func testOSC8EndedByStringTerminatorWithParametersAndSemicolonsInTheURI() {
        var screen = TerminalScreen(columns: 40, rows: 5)
        screen.write("\(esc)]8;id=a1;https://a.test/?q=1;2\(esc)\\A\(esc)]8;;\(esc)\\B")
        XCTAssertEqual(screen.styledLines()[0].spans, [
            TerminalStyledSpan(text: "A", style: .default, hyperlink: "https://a.test/?q=1;2"),
            TerminalStyledSpan(text: "B", style: .default),
        ])
    }

    func testOSC8CutAcrossWritesAndStyleChangesInsideOneLink() {
        var screen = TerminalScreen(columns: 40, rows: 5)
        screen.write("\(esc)]8;;https://split.test")
        screen.write("\u{07}\(esc)[1mbo\(esc)[0mld\(esc)]8;;\u{07}")
        XCTAssertEqual(screen.styledLines()[0].spans, [
            TerminalStyledSpan(text: "bo", style: TerminalCellStyle(bold: true), hyperlink: "https://split.test"),
            TerminalStyledSpan(text: "ld", style: .default, hyperlink: "https://split.test"),
        ])
    }

    func testOtherOperatingSystemCommandsLeaveNoHyperlink() {
        var screen = TerminalScreen(columns: 40, rows: 5)
        screen.write("\(esc)]0;window title\u{07}abc\(esc)]8;;https://x.test\(esc)[0mdef")
        // An OSC 8 that an escape cuts off never takes effect.
        XCTAssertEqual(screen.styledLines()[0].spans, [TerminalStyledSpan(text: "abcdef", style: .default)])
    }

    func testAHyperlinkFollowsTheTextIntoScrollbackAndAcrossAWrap() {
        var screen = TerminalScreen(columns: 4, rows: 2)
        screen.write("\(esc)]8;;https://wrap.test\u{07}abcdef\(esc)]8;;\u{07}\r\nx\r\ny")
        let lines = screen.styledLines()
        XCTAssertEqual(lines[0].isScrollback, true)
        XCTAssertEqual(lines[0].spans, [TerminalStyledSpan(text: "abcd", style: .default, hyperlink: "https://wrap.test")])
        XCTAssertEqual(lines[1].spans, [TerminalStyledSpan(text: "ef", style: .default, hyperlink: "https://wrap.test")])
    }

    // MARK: - Mouse reporting

    func testMouseTrackingModesFollowDECSETAndDECRST() {
        var screen = TerminalScreen(columns: 20, rows: 5)
        XCTAssertEqual(screen.mouseTrackingMode, .none)
        XCTAssertFalse(screen.sgrMouseMode)

        screen.write("\(esc)[?1000h")
        XCTAssertEqual(screen.mouseTrackingMode, .x10)
        screen.write("\(esc)[?1002;1006h")
        XCTAssertEqual(screen.mouseTrackingMode, .buttonEvent)
        XCTAssertTrue(screen.sgrMouseMode)
        screen.write("\(esc)[?1003h")
        XCTAssertEqual(screen.mouseTrackingMode, .anyEvent)

        // The alternate screen keeps the modes a full-screen program set.
        screen.write("\(esc)[?1049h\(esc)[?1049l")
        XCTAssertEqual(screen.mouseTrackingMode, .anyEvent)

        screen.write("\(esc)[?1003l")
        XCTAssertEqual(screen.mouseTrackingMode, .none)
        screen.write("\(esc)[?1006l")
        XCTAssertFalse(screen.sgrMouseMode)

        screen.write("\(esc)[?1002;1006h\(esc)c")
        XCTAssertEqual(screen.mouseTrackingMode, .none)
        XCTAssertFalse(screen.sgrMouseMode)
    }

    func testSGRMouseEncoding() {
        XCTAssertEqual(TerminalScreen.encodeSGRMouse(button: 0, col: 5, row: 3, pressed: true), "\u{1B}[<0;5;3M")
        XCTAssertEqual(TerminalScreen.encodeSGRMouse(button: 32, col: 12, row: 40, pressed: true), "\u{1B}[<32;12;40M")
        XCTAssertEqual(TerminalScreen.encodeSGRMouse(button: 0, col: 0, row: -2, pressed: false), "\u{1B}[<0;1;1m")
    }

    // MARK: - Search

    func testSearchFindsMatchesInScrollbackAndOnScreen() {
        var screen = TerminalScreen(columns: 20, rows: 2)
        screen.write("Hello world\r\nfoo\r\nhello HELLO")
        XCTAssertEqual(screen.styledLines().map(\.text), ["Hello world", "foo", "hello HELLO"])

        XCTAssertEqual(screen.search(query: "hello"), [
            TerminalSearchMatch(lineIndex: 0, utf16Location: 0, utf16Length: 5),
            TerminalSearchMatch(lineIndex: 2, utf16Location: 0, utf16Length: 5),
            TerminalSearchMatch(lineIndex: 2, utf16Location: 6, utf16Length: 5),
        ])
        XCTAssertEqual(screen.search(query: "hello", caseSensitive: true), [
            TerminalSearchMatch(lineIndex: 2, utf16Location: 0, utf16Length: 5),
        ])
        XCTAssertEqual(screen.search(query: ""), [])
        XCTAssertEqual(screen.search(query: "absent"), [])
    }

    func testSearchCountsUTF16ForWideCharactersAndEmoji() {
        var screen = TerminalScreen(columns: 30, rows: 5)
        screen.write("한글 hello\r\n😀hello aaaa")
        XCTAssertEqual(screen.search(query: "hello"), [
            TerminalSearchMatch(lineIndex: 0, utf16Location: 3, utf16Length: 5),
            TerminalSearchMatch(lineIndex: 1, utf16Location: 2, utf16Length: 5),
        ])
        // Matches do not overlap.
        XCTAssertEqual(screen.search(query: "aa").map(\.utf16Location), [8, 10])
    }

    // MARK: - Links

    func testDetectsURLsAndFilePathsWithLines() {
        var screen = TerminalScreen(columns: 120, rows: 5)
        screen.write("see (https://example.com/a?b=1). then src/app/main.swift:42 and ./README.md\r\n")
        screen.write("main.swift:3:5: error, version 1.2.3, e.g. this, example.com")
        let links = screen.detectLinks()
        XCTAssertEqual(links.map(\.target), ["https://example.com/a?b=1", "src/app/main.swift", "./README.md", "main.swift"])
        XCTAssertEqual(links.map(\.kind), [
            .url,
            .filePath(path: "src/app/main.swift", line: 42),
            .filePath(path: "./README.md", line: nil),
            .filePath(path: "main.swift", line: 3),
        ])
        let line0 = screen.styledLines()[0].text as NSString
        XCTAssertEqual(line0.substring(with: NSRange(location: links[0].utf16Location, length: links[0].utf16Length)), "https://example.com/a?b=1")
        XCTAssertEqual(line0.substring(with: NSRange(location: links[1].utf16Location, length: links[1].utf16Length)), "src/app/main.swift:42")
        XCTAssertEqual(links[3].lineIndex, 1)
        XCTAssertEqual(links[3].utf16Length, "main.swift:3:5".utf16.count)
        XCTAssertEqual(Set(links.map(\.id)).count, links.count)
    }

    func testOSC8LinksComeFirstAndHideTheTextUnderThem() {
        var screen = TerminalScreen(columns: 80, rows: 5)
        screen.write("\(esc)]8;;https://docs.test/x\u{07}https://shown.test\(esc)]8;;\u{07} ")
        screen.write("\(esc)]8;;file:///w/app/a.swift\u{07}a.swift\(esc)]8;;\u{07} https://plain.test")
        let links = screen.detectLinks()
        XCTAssertEqual(links.map(\.target), ["https://docs.test/x", "file:///w/app/a.swift", "https://plain.test"])
        XCTAssertEqual(links.map(\.kind), [.url, .filePath(path: "/w/app/a.swift", line: nil), .url])
        XCTAssertEqual(links[0].utf16Location, 0)
        XCTAssertEqual(links[0].utf16Length, "https://shown.test".utf16.count)
    }

    func testOlderSpanInitializerHasNoHyperlink() {
        let span = TerminalStyledSpan(text: "x", style: .default)
        XCTAssertNil(span.hyperlink)
        XCTAssertNotEqual(span, TerminalStyledSpan(text: "x", style: .default, hyperlink: "https://a.test"))
    }
}
