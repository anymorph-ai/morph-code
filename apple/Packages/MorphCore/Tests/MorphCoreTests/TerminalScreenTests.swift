import XCTest
@testable import MorphCore

final class TerminalScreenTests: XCTestCase {
    /// zsh with a powerline prompt running a command typed before its prompt appeared, as a Mac's shell sent it.
    private static let zshSession = [
        // The terminal echoes the command typed before the shell is ready.
        "printf 'a\\tb\\n'; ls; echo cap\"done\"\r\n",
        // zsh marks a line left without a newline with %, then overwrites the mark.
        "\u{1B}[1m\u{1B}[7m%\u{1B}[27m\u{1B}[1m\u{1B}[0m" + String(repeating: " ", count: 99) + "\r \r",
        // Window title and folder.
        "\u{1B}]2;dev@morph-test-machine01:/private/tmp/example/qa-repo\u{07}\u{1B}]1;..ample/qa-repo\u{07}",
        "\u{1B}]7;file://morph-test-machine.hom/private/tmp/example/qa-repo\u{1B}\\\r",
        // The prompt.
        "\u{1B}[0m\u{1B}[27m\u{1B}[24m\u{1B}[J\u{1B}[39m\u{1B}[0m\u{1B}[49m\u{1B}[40m\u{1B}[39m dev@morph-test-machine01 ",
        "\u{1B}[44m\u{1B}[30m\u{E0B0}\u{1B}[30m /private/tmp/example/qa-repo \u{1B}[42m\u{1B}[34m\u{E0B0}",
        "\u{1B}[30m \u{E0A0} master \u{1B}[49m\u{1B}[32m\u{E0B0}\u{1B}[39m \u{1B}[K\u{1B}[?1h\u{1B}=\u{1B}[?2004h",
        // The line editor draws the command past the last column,
        "p\u{08}printf 'a\\tb\\n'; ls; echo cap\" \r\u{1B}[K\u{1B}[Kd\rdone\"",
        // then goes back up and colors it word by word, moving the cursor over the rest.
        "\u{1B}[A\u{1B}[65C\u{1B}[32mp\u{1B}[32mr\u{1B}[32mi\u{1B}[32mn\u{1B}[32mt\u{1B}[32mf\u{1B}[39m ",
        "\u{1B}[33m'\u{1B}[33ma\u{1B}[33m\\\u{1B}[33mt\u{1B}[33mb\u{1B}[33m\\\u{1B}[33mn\u{1B}[33m'\u{1B}[39m",
        "\u{1B}[2C\u{1B}[32ml\u{1B}[32ms\u{1B}[39m\u{1B}[2C\u{1B}[32me\u{1B}[32mc\u{1B}[32mh\u{1B}[32mo\u{1B}[39m",
        "\u{1B}[4C\u{1B}[33m\"\u{1B}[33md\u{1B}[33mo\u{1B}[33mn\u{1B}[33me\u{1B}[33m\"\u{1B}[39m",
        "\u{1B}[?1l\u{1B}>\u{1B}[?2004l\r\r\n",
        // The command's output.
        "\u{1B}]2;printf 'a\\tb\\n'; ls -G; echo cap\"done\"\u{07}\u{1B}]1;printf\u{07}a\tb\r\nnotes.md\r\ncapdone\r\n",
    ].joined()

    func testShellPromptAndLineEditorReadAsPlainText() {
        let expected = [
            "printf 'a\\tb\\n'; ls; echo cap\"done\"",
            " dev@morph-test-machine01 \u{E0B0} /private/tmp/example/qa-repo \u{E0B0} \u{E0A0} master \u{E0B0} "
                + "printf 'a\\tb\\n'; ls; echo cap\"done\"",
            "a       b",
            "notes.md",
            "capdone",
        ].joined(separator: "\n")

        var screen = TerminalScreen(columns: 100, rows: 28)
        screen.write(Self.zshSession)
        XCTAssertEqual(screen.text, expected)

        // Output arrives in pieces that can end inside an escape sequence.
        var pieces = TerminalScreen(columns: 100, rows: 28)
        for character in Self.zshSession {
            pieces.write(String(character))
        }
        XCTAssertEqual(pieces.text, expected)
    }

    func testCarriageReturnRewritesTheLine() {
        var screen = TerminalScreen(columns: 80, rows: 24)
        screen.write("10%\r50%\r100%\r\ndone\r\n")
        XCTAssertEqual(screen.text, "100%\ndone")
    }

    func testWideCharactersTakeTwoColumns() {
        var screen = TerminalScreen(columns: 80, rows: 24)
        // Moving two columns lands on the second character, which the x cuts in half.
        screen.write("가나다\r\u{1B}[2Cx")
        XCTAssertEqual(screen.text, "가x 다")

        // A wide character with one column left starts the next row.
        var narrow = TerminalScreen(columns: 5, rows: 4)
        narrow.write("abcd가")
        XCTAssertEqual(narrow.text, "abcd가")
    }

    func testRowsScrolledOffKeepTheirLines() {
        var screen = TerminalScreen(columns: 10, rows: 3)
        screen.write("abcdefghijklmnopqrstuvwxy\r\n1\r\n2\r\n3")
        XCTAssertEqual(screen.text, "abcdefghijklmnopqrstuvwxy\n1\n2\n3")
    }

    func testClearEmptiesScreenAndScrolledLines() {
        var screen = TerminalScreen(columns: 20, rows: 3)
        screen.write("one\r\ntwo\r\nthree\r\nfour\r\n")
        screen.write("\u{1B}[H\u{1B}[2J\u{1B}[3J$ ")
        XCTAssertEqual(screen.text, "$")
    }

    func testLongOutputKeepsItsNewestLines() {
        var screen = TerminalScreen(columns: 80, rows: 24)
        for line in 0..<20_000 {
            screen.write("line \(line)\r\n")
        }
        let text = screen.text
        XCTAssertTrue(text.hasSuffix("line 19998\nline 19999"))
        XCTAssertFalse(text.hasPrefix("line 0\n"))
        XCTAssertLessThan(text.utf8.count, 70_000)
    }
}

