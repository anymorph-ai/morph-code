import XCTest
@testable import MorphCore

final class TerminalScreenStyleTests: XCTestCase {
    private func spans(_ screen: TerminalScreen, line: Int) -> [TerminalStyledSpan] {
        screen.styledLines()[line].spans
    }

    func testSGRColorsAndAttributesMakeStyledSpans() {
        var screen = TerminalScreen(columns: 40, rows: 5)
        screen.write("\u{1B}[1;31mred\u{1B}[0m plain\u{1B}[2;3;4;7mx\u{1B}[22;23;24;27my")
        XCTAssertEqual(screen.text, "red plainxy")
        XCTAssertEqual(spans(screen, line: 0), [
            TerminalStyledSpan(text: "red", style: TerminalCellStyle(fg: .standard(1), bold: true)),
            TerminalStyledSpan(text: " plain", style: .default),
            TerminalStyledSpan(text: "x", style: TerminalCellStyle(dim: true, italic: true, underline: true, inverse: true)),
            TerminalStyledSpan(text: "y", style: .default),
        ])

        var bright = TerminalScreen(columns: 40, rows: 5)
        bright.write("\u{1B}[92;104mA\u{1B}[39mB\u{1B}[49mC\u{1B}[45mD\u{1B}[mE")
        XCTAssertEqual(spans(bright, line: 0), [
            TerminalStyledSpan(text: "A", style: TerminalCellStyle(fg: .bright(2), bg: .bright(4))),
            TerminalStyledSpan(text: "B", style: TerminalCellStyle(bg: .bright(4))),
            TerminalStyledSpan(text: "C", style: .default),
            TerminalStyledSpan(text: "D", style: TerminalCellStyle(bg: .standard(5))),
            TerminalStyledSpan(text: "E", style: .default),
        ])
    }

    func testPaletteAndTrueColors() {
        var screen = TerminalScreen(columns: 40, rows: 5)
        screen.write("\u{1B}[38;5;208mA\u{1B}[48;2;10;20;30mB\u{1B}[39;49mC\u{1B}[38:2::1:2:3mD\u{1B}[38:5:42mE\u{1B}[0;1;38;5;9mF")
        XCTAssertEqual(spans(screen, line: 0), [
            TerminalStyledSpan(text: "A", style: TerminalCellStyle(fg: .palette256(208))),
            TerminalStyledSpan(text: "B", style: TerminalCellStyle(fg: .palette256(208), bg: .rgb(10, 20, 30))),
            TerminalStyledSpan(text: "C", style: .default),
            TerminalStyledSpan(text: "D", style: TerminalCellStyle(fg: .rgb(1, 2, 3))),
            TerminalStyledSpan(text: "E", style: TerminalCellStyle(fg: .palette256(42))),
            TerminalStyledSpan(text: "F", style: TerminalCellStyle(fg: .palette256(9), bold: true)),
        ])
        XCTAssertEqual(TerminalColor.standard(1).paletteIndex, 1)
        XCTAssertEqual(TerminalColor.bright(1).paletteIndex, 9)
        XCTAssertNil(TerminalColor.default.resolvedRGB)
        XCTAssertEqual(TerminalColor.palette256(16).resolvedRGB?.red, 0)
        XCTAssertEqual(TerminalColor.palette256(231).resolvedRGB?.blue, 255)
        XCTAssertEqual(TerminalColor.palette256(244).resolvedRGB?.green, 128)
        XCTAssertEqual(TerminalColor.rgb(1, 2, 3).resolvedRGB?.green, 2)
    }

    func testErasingWithABackgroundFillsTheRow() {
        var screen = TerminalScreen(columns: 6, rows: 3)
        screen.write("ab\u{1B}[44m\u{1B}[K")
        XCTAssertEqual(screen.text, "ab")
        XCTAssertEqual(spans(screen, line: 0), [
            TerminalStyledSpan(text: "ab", style: .default),
            TerminalStyledSpan(text: "    ", style: TerminalCellStyle(bg: .standard(4))),
        ])
    }

    func testAlternateScreenKeepsTheMainScreen() {
        var screen = TerminalScreen(columns: 20, rows: 4)
        screen.write("main\r\n")
        screen.write("\u{1B}[?1049h\u{1B}[H\u{1B}[7mvim\u{1B}[0m")
        XCTAssertTrue(screen.isAlternateScreen)
        XCTAssertEqual(screen.text, "vim")
        let alternate = screen.styledLines()
        XCTAssertEqual(alternate.count, 4)
        XCTAssertEqual(alternate[0].text, "vim")
        XCTAssertFalse(alternate.contains { $0.isScrollback })

        // Scrolling on the alternate screen keeps nothing.
        screen.write("\r\n1\r\n2\r\n3\r\n4")
        screen.write("\u{1B}[?1049l")
        XCTAssertFalse(screen.isAlternateScreen)
        XCTAssertEqual(screen.text, "main")
        XCTAssertEqual(screen.cursorRow, 1)
        XCTAssertEqual(screen.cursorColumn, 0)

        var legacy = TerminalScreen(columns: 20, rows: 4)
        legacy.write("shell")
        legacy.write("\u{1B}[?47h\u{1B}[Hless")
        XCTAssertEqual(legacy.text, "less")
        legacy.write("\u{1B}[?47l")
        XCTAssertEqual(legacy.text, "shell")
    }

    func testCursorVisibility() {
        var screen = TerminalScreen(columns: 20, rows: 4)
        XCTAssertTrue(screen.cursorVisible)
        screen.write("\u{1B}[?25l")
        XCTAssertFalse(screen.cursorVisible)
        screen.write("\u{1B}[?25h")
        XCTAssertTrue(screen.cursorVisible)
    }

    func testResizeKeepsTheCursorRowAndCutsWideRows() {
        var screen = TerminalScreen(columns: 10, rows: 3)
        screen.write("1\r\n2\r\n3")
        screen.resize(columns: 10, rows: 2)
        XCTAssertEqual(screen.rows, 2)
        XCTAssertEqual(screen.text, "1\n2\n3")
        XCTAssertEqual(screen.cursorRow, 1)
        XCTAssertEqual(screen.styledLines().map(\.isScrollback), [true, false, false])

        var narrow = TerminalScreen(columns: 10, rows: 3)
        narrow.write("abcdefgh")
        narrow.resize(columns: 4, rows: 3)
        XCTAssertEqual(narrow.columns, 4)
        XCTAssertEqual(narrow.text, "abcd")
        XCTAssertEqual(narrow.cursorColumn, 3)
        narrow.write("\r\nxyz")
        XCTAssertEqual(narrow.text, "abcd\nxyz")

        // Rows below the cursor with nothing on them go first.
        var tall = TerminalScreen(columns: 10, rows: 5)
        tall.write("top\u{1B}[5;1H\u{1B}[H")
        tall.resize(columns: 10, rows: 2)
        XCTAssertEqual(tall.text, "top")
        XCTAssertEqual(tall.cursorRow, 0)
    }

    func testScrollRegionInsertAndDeleteLines() {
        var screen = TerminalScreen(columns: 10, rows: 5)
        screen.write("a\r\nb\r\nc\r\nd\r\ne")
        screen.write("\u{1B}[2;4r\u{1B}[4;1H\n")
        XCTAssertEqual(screen.text, "a\nc\nd\n\ne")
        XCTAssertFalse(screen.styledLines().contains { $0.isScrollback })

        var lines = TerminalScreen(columns: 10, rows: 5)
        lines.write("a\r\nb\r\nc")
        lines.write("\u{1B}[2;1H\u{1B}[L")
        XCTAssertEqual(lines.text, "a\n\nb\nc")
        lines.write("\u{1B}[M")
        XCTAssertEqual(lines.text, "a\nb\nc")
        // A reverse index at the top pushes the rows down.
        lines.write("\u{1B}[H\u{1B}M")
        XCTAssertEqual(lines.text, "\na\nb\nc")
    }

    func testScrolledOffRowsKeepTheirStyles() {
        var screen = TerminalScreen(columns: 10, rows: 2)
        screen.write("\u{1B}[32mone\u{1B}[0m\r\ntwo\r\nthree")
        XCTAssertEqual(screen.text, "one\ntwo\nthree")
        let lines = screen.styledLines()
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].isScrollback)
        XCTAssertEqual(lines[0].spans, [TerminalStyledSpan(text: "one", style: TerminalCellStyle(fg: .standard(2)))])
        XCTAssertEqual(lines[1].text, "two")
        XCTAssertFalse(lines[2].isScrollback)

        screen.write("\u{1B}[3J")
        XCTAssertFalse(screen.styledLines().contains { $0.isScrollback })
    }

    func testSavedCursorKeepsItsStyle() {
        var screen = TerminalScreen(columns: 20, rows: 3)
        screen.write("\u{1B}[31m\u{1B}7\u{1B}[0mab\u{1B}8c")
        XCTAssertEqual(screen.text, "cb")
        XCTAssertEqual(spans(screen, line: 0).first, TerminalStyledSpan(text: "c", style: TerminalCellStyle(fg: .standard(1))))
    }
}
