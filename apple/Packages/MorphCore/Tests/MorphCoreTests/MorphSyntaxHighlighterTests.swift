import XCTest
@testable import MorphCore

final class MorphSyntaxHighlighterTests: XCTestCase {
    private func kinds(_ line: [SyntaxToken]) -> [SyntaxTokenKind] {
        line.map(\.kind)
    }

    private func token(_ line: [SyntaxToken], _ text: String) -> SyntaxToken? {
        line.first { $0.text == text }
    }

    func testDetectLanguageReadsFenceHintsThenFileExtensions() {
        XCTAssertEqual(MorphSyntaxHighlighter.detectLanguage(hint: "ts", filePath: nil), "typescript")
        XCTAssertEqual(MorphSyntaxHighlighter.detectLanguage(hint: "TSX", filePath: nil), "typescript")
        XCTAssertEqual(MorphSyntaxHighlighter.detectLanguage(hint: "language-python", filePath: nil), "python")
        XCTAssertEqual(MorphSyntaxHighlighter.detectLanguage(hint: "bash title=run.sh", filePath: nil), "shell")
        XCTAssertEqual(MorphSyntaxHighlighter.detectLanguage(hint: nil, filePath: "apple/Sources/App.swift"), "swift")
        XCTAssertEqual(MorphSyntaxHighlighter.detectLanguage(hint: "", filePath: "src/main.rs"), "rust")
        XCTAssertEqual(MorphSyntaxHighlighter.detectLanguage(hint: nil, filePath: "server/go.mod"), "go")
        let expected: [String: String] = [
            "a.go": "go", "a.ts": "typescript", "a.tsx": "typescript", "a.js": "javascript", "a.jsx": "javascript",
            "a.py": "python", "a.rs": "rust", "a.json": "json", "a.yaml": "yaml", "a.yml": "yaml", "a.sh": "shell",
            "a.bash": "shell", "a.zsh": "shell", "a.sql": "sql", "a.html": "html", "a.css": "css", "a.diff": "diff",
            "a.patch": "diff", "a.md": "markdown", "a.swift": "swift",
        ]
        for (path, language) in expected {
            XCTAssertEqual(MorphSyntaxHighlighter.detectLanguage(hint: nil, filePath: path), language, path)
        }
        // A fence the highlighter does not know keeps its name; nothing at all reads as plain.
        XCTAssertEqual(MorphSyntaxHighlighter.detectLanguage(hint: "Kotlin", filePath: nil), "kotlin")
        XCTAssertEqual(MorphSyntaxHighlighter.detectLanguage(hint: "kotlin", filePath: "Main.swift"), "swift")
        XCTAssertEqual(MorphSyntaxHighlighter.detectLanguage(hint: nil, filePath: nil), "plain")
        XCTAssertEqual(MorphSyntaxHighlighter.detectLanguage(hint: nil, filePath: "LICENSE"), "plain")
    }

    func testSwiftKeywordsStringsWithEscapesAndLineComments() {
        let lines = MorphSyntaxHighlighter.tokenize(#"let name = "a\"b" // note"#, language: "swift")
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0], [
            SyntaxToken(text: "let", kind: .keyword),
            SyntaxToken(text: " name ", kind: .plain),
            SyntaxToken(text: "=", kind: .operator),
            SyntaxToken(text: " ", kind: .plain),
            SyntaxToken(text: #""a\"b""#, kind: .string),
            SyntaxToken(text: " ", kind: .plain),
            SyntaxToken(text: "// note", kind: .comment),
        ])
        // Tokens put back together are the line.
        XCTAssertEqual(lines[0].map(\.text).joined(), #"let name = "a\"b" // note"#)
    }

    func testTypesFunctionsPropertiesNumbersAndAttributes() {
        let line = MorphSyntaxHighlighter.tokenize("@MainActor func load(_ id: String) -> Int { store.fetch(0x1F, 3.14, 1e10) }", language: "swift")[0]
        XCTAssertEqual(token(line, "@MainActor")?.kind, .keyword)
        XCTAssertEqual(token(line, "func")?.kind, .keyword)
        XCTAssertEqual(token(line, "load")?.kind, .function)
        XCTAssertEqual(token(line, "String")?.kind, .type)
        XCTAssertEqual(token(line, "Int")?.kind, .type)
        XCTAssertEqual(token(line, "fetch")?.kind, .function)
        XCTAssertEqual(token(line, "0x1F")?.kind, .number)
        XCTAssertEqual(token(line, "3.14")?.kind, .number)
        XCTAssertEqual(token(line, "1e10")?.kind, .number)
        XCTAssertEqual(token(line, "->")?.kind, .operator)

        let property = MorphSyntaxHighlighter.tokenize("config.timeout = 30", language: "typescript")[0]
        XCTAssertEqual(token(property, "timeout")?.kind, .property)
        XCTAssertEqual(token(property, "30")?.kind, .number)
    }

    func testBlockCommentsCarryAcrossLines() {
        let lines = MorphSyntaxHighlighter.tokenize("a /* one\ntwo\nthree */ b", language: "go")
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0], [SyntaxToken(text: "a ", kind: .plain), SyntaxToken(text: "/* one", kind: .comment)])
        XCTAssertEqual(lines[1], [SyntaxToken(text: "two", kind: .comment)])
        XCTAssertEqual(lines[2], [SyntaxToken(text: "three */", kind: .comment), SyntaxToken(text: " b", kind: .plain)])
    }

    func testMultilineStringsCarryAcrossLines() {
        let python = MorphSyntaxHighlighter.tokenize("x = \"\"\"doc\n# not a comment\n\"\"\" # real", language: "python")
        XCTAssertEqual(python[1], [SyntaxToken(text: "# not a comment", kind: .string)])
        XCTAssertEqual(python[2].first, SyntaxToken(text: "\"\"\"", kind: .string))
        XCTAssertEqual(python[2].last, SyntaxToken(text: "# real", kind: .comment))

        let goRaw = MorphSyntaxHighlighter.tokenize("s := `raw \\\nstill raw` + 1", language: "go")
        XCTAssertEqual(goRaw[0].last?.kind, .string)
        XCTAssertEqual(goRaw[1].first, SyntaxToken(text: "still raw`", kind: .string))
        XCTAssertEqual(goRaw[1].last, SyntaxToken(text: "1", kind: .number))

        let template = MorphSyntaxHighlighter.tokenize("const s = `a\n${b}`;", language: "javascript")
        XCTAssertEqual(template[1].first?.kind, .string)
    }

    func testHashDashAndSlashCommentsPerLanguage() {
        XCTAssertEqual(MorphSyntaxHighlighter.tokenize("# heading", language: "python")[0], [SyntaxToken(text: "# heading", kind: .comment)])
        XCTAssertEqual(MorphSyntaxHighlighter.tokenize("SELECT 1 -- why", language: "sql")[0].last, SyntaxToken(text: "-- why", kind: .comment))
        XCTAssertEqual(MorphSyntaxHighlighter.tokenize("x // y", language: "rust")[0].last, SyntaxToken(text: "// y", kind: .comment))

        // Shell only starts a comment at a blank: a#b is a word and $# a variable.
        let shell = MorphSyntaxHighlighter.tokenize("echo a#b $# $HOME ${PATH} # done", language: "bash")[0]
        XCTAssertEqual(token(shell, "echo")?.kind, .keyword)
        XCTAssertEqual(token(shell, "$#")?.kind, .property)
        XCTAssertEqual(token(shell, "$HOME")?.kind, .property)
        XCTAssertEqual(token(shell, "${PATH}")?.kind, .property)
        XCTAssertEqual(shell.last, SyntaxToken(text: "# done", kind: .comment))
        XCTAssertFalse(shell.contains { $0.kind == .comment && $0.text.contains("a#b") })
    }

    func testSQLKeywordsAreCaseInsensitive() {
        let line = MorphSyntaxHighlighter.tokenize("select id FROM users WHERE name = 'kim' LIMIT 10", language: "sql")[0]
        XCTAssertEqual(token(line, "select")?.kind, .keyword)
        XCTAssertEqual(token(line, "FROM")?.kind, .keyword)
        XCTAssertEqual(token(line, "'kim'")?.kind, .string)
        XCTAssertEqual(token(line, "10")?.kind, .number)
    }

    func testJSONAndYAMLKeysAreProperties() {
        let json = MorphSyntaxHighlighter.tokenize(#"{"name": "morph", "ok": true, "n": -2.5}"#, language: "json")[0]
        XCTAssertEqual(token(json, #""name""#)?.kind, .property)
        XCTAssertEqual(token(json, #""morph""#)?.kind, .string)
        XCTAssertEqual(token(json, "true")?.kind, .keyword)
        XCTAssertEqual(token(json, "2.5")?.kind, .number)

        let yaml = MorphSyntaxHighlighter.tokenize("services:\n  web-app:\n    port: 8080 # http\n    url: http://a#b", language: "yaml")
        XCTAssertEqual(yaml[0].first, SyntaxToken(text: "services", kind: .property))
        XCTAssertEqual(token(yaml[1], "web-app")?.kind, .property)
        XCTAssertEqual(token(yaml[2], "8080")?.kind, .number)
        XCTAssertEqual(yaml[2].last, SyntaxToken(text: "# http", kind: .comment))
        XCTAssertFalse(yaml[3].contains { $0.kind == .comment })
    }

    func testRustLifetimesAndCharacters() {
        let line = MorphSyntaxHighlighter.tokenize("fn f<'a>(s: &'a str) -> char { 'x' }", language: "rust")[0]
        XCTAssertEqual(token(line, "'a")?.kind, .type)
        XCTAssertEqual(token(line, "'x'")?.kind, .string)
        XCTAssertEqual(token(line, "str")?.kind, .type)
    }

    func testMarkupAndStyles() {
        let html = MorphSyntaxHighlighter.tokenize(#"<div class="a">hi</div> <!-- note -->"#, language: "html")[0]
        XCTAssertEqual(token(html, "div")?.kind, .keyword)
        XCTAssertEqual(token(html, "class")?.kind, .property)
        XCTAssertEqual(token(html, #""a""#)?.kind, .string)
        XCTAssertEqual(html.last, SyntaxToken(text: "<!-- note -->", kind: .comment))

        let css = MorphSyntaxHighlighter.tokenize(".card { color: #fff; margin: 10px; } /* x */", language: "css")[0]
        XCTAssertEqual(token(css, "color")?.kind, .property)
        XCTAssertEqual(token(css, "#fff")?.kind, .number)
        XCTAssertEqual(token(css, "10px")?.kind, .number)
        XCTAssertEqual(css.last, SyntaxToken(text: "/* x */", kind: .comment))
    }

    func testDiffLinesAreWholeTokens() {
        let diff = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1,2 +1,2 @@\n context\n-old\n+new\n"
        let lines = MorphSyntaxHighlighter.tokenize(diff, language: "patch")
        XCTAssertEqual(lines.count, 7)
        XCTAssertEqual(lines.map { $0.first?.kind }, [.diffHeader, .diffHeader, .diffHeader, .diffHeader, .plain, .diffRemove, .diffAdd])
        XCTAssertEqual(lines[6], [SyntaxToken(text: "+new", kind: .diffAdd)])
    }

    func testLinesBlankLinesAndUnknownInput() {
        // A trailing newline adds no line; CRLF loses its CR; a blank line has no tokens.
        let lines = MorphSyntaxHighlighter.tokenize("a\r\n\r\nb\n", language: "plain")
        XCTAssertEqual(lines, [[SyntaxToken(text: "a", kind: .plain)], [], [SyntaxToken(text: "b", kind: .plain)]])
        XCTAssertEqual(MorphSyntaxHighlighter.tokenize("", language: "swift"), [[]])

        // An unterminated string runs to the end of its line and the next line starts fresh.
        let open = MorphSyntaxHighlighter.tokenize("let s = \"oops\nlet t = 1", language: "swift")
        XCTAssertEqual(open[0].last, SyntaxToken(text: "\"oops", kind: .string))
        XCTAssertEqual(open[1].first, SyntaxToken(text: "let", kind: .keyword))

        // Languages without rules still get comments, strings and numbers, and nothing is lost.
        let kotlin = MorphSyntaxHighlighter.tokenize("val x = \"s\" // c 42", language: "kotlin")[0]
        XCTAssertEqual(kotlin.last?.kind, .comment)
        XCTAssertEqual(token(kotlin, "\"s\"")?.kind, .string)
        let messy = "\u{1B}[31m 가나다 🙂 \\ ` ' \" /* ${ "
        for language in ["swift", "go", "typescript", "python", "rust", "json", "yaml", "shell", "sql", "html", "css", "markdown", nil] {
            let tokens = MorphSyntaxHighlighter.tokenize(messy, language: language)
            XCTAssertEqual(tokens.flatMap { $0 }.map(\.text).joined(), messy, language ?? "nil")
        }
    }
}
