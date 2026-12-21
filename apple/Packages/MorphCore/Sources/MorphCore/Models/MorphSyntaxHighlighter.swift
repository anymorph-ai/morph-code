import Foundation

/// What a piece of source code is, for coloring it. The app maps each kind to a color of its own theme.
public enum SyntaxTokenKind: String, Sendable, Equatable {
    case plain
    case keyword
    case type
    case string
    case number
    case comment
    case property
    case function
    case `operator`
    case diffAdd
    case diffRemove
    case diffHeader
}

/// A run of characters on one line that share a kind.
public struct SyntaxToken: Sendable, Equatable {
    public let text: String
    public let kind: SyntaxTokenKind

    public init(text: String, kind: SyntaxTokenKind) {
        self.text = text
        self.kind = kind
    }
}

/// A small, dependency-free highlighter for the code blocks, diffs and files Morph Code shows. It is a lexer, not a
/// parser: it knows comments, strings, numbers, keywords and a few naming conventions per language, which is what a
/// reader's eye needs, and it never fails on code it does not understand. Lines come back one by one so a view can
/// number them and render only the visible ones.
public enum MorphSyntaxHighlighter {
    // MARK: - Language detection

    private static let aliases: [String: String] = [
        "swift": "swift",
        "go": "go", "golang": "go",
        "ts": "typescript", "tsx": "typescript", "typescript": "typescript", "mts": "typescript", "cts": "typescript",
        "js": "javascript", "jsx": "javascript", "javascript": "javascript", "mjs": "javascript", "cjs": "javascript",
        "node": "javascript",
        "py": "python", "python": "python", "python3": "python",
        "rs": "rust", "rust": "rust",
        "json": "json", "jsonc": "json", "json5": "json",
        "yaml": "yaml", "yml": "yaml",
        "sh": "shell", "bash": "shell", "zsh": "shell", "shell": "shell", "console": "shell", "shellscript": "shell",
        "fish": "shell",
        "sql": "sql", "postgres": "sql", "postgresql": "sql", "sqlite": "sql", "mysql": "sql",
        "html": "html", "htm": "html", "xml": "html", "svg": "html", "plist": "html", "vue": "html",
        "css": "css", "scss": "css", "less": "css",
        "diff": "diff", "patch": "diff", "udiff": "diff",
        "md": "markdown", "markdown": "markdown", "mdx": "markdown",
        "text": "plain", "txt": "plain", "plain": "plain", "plaintext": "plain",
    ]

    private static let fileNames: [String: String] = [
        "dockerfile": "shell", "makefile": "shell", ".zshrc": "shell", ".bashrc": "shell", ".profile": "shell",
        ".env": "shell", "package.json": "json", "tsconfig.json": "json", "go.mod": "go",
    ]

    /// The language a code block or file is in: the fence's hint when it names one, then the file's extension, then
    /// "plain". A hint this highlighter does not know comes back lowercased, and highlights with the generic rules.
    public static func detectLanguage(hint: String?, filePath: String?) -> String {
        if let raw = hint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty {
            // A fence can say "ts title=x.ts" or "language-swift".
            let first = raw.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "{" }).first.map(String.init) ?? raw
            let name = first.hasPrefix("language-") ? String(first.dropFirst("language-".count)) : first
            if let known = aliases[name] {
                return known
            }
            if filePath?.isEmpty ?? true {
                return name
            }
        }
        if let path = filePath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            let fileName = (path as NSString).lastPathComponent.lowercased()
            if let known = fileNames[fileName] {
                return known
            }
            let ext = (fileName as NSString).pathExtension
            if !ext.isEmpty, let known = aliases[ext] {
                return known
            }
        }
        if let raw = hint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty {
            return raw
        }
        return "plain"
    }

    // MARK: - Language rules

    private struct Spec: Sendable {
        var keywords: Set<String> = []
        var types: Set<String> = []
        var lineComments: [String] = [] {
            didSet { lineCommentChars = lineComments.map { (raw: $0, chars: Array($0)) } }
        }
        var lineCommentChars: [(raw: String, chars: [Character])] = []
        var blockComment: (open: String, close: String)? {
            didSet {
                blockCommentOpenChars = blockComment.map { Array($0.open) }
                blockCommentCloseChars = blockComment.map { Array($0.close) }
            }
        }
        var blockCommentOpenChars: [Character]?
        var blockCommentCloseChars: [Character]?
        /// Quotes that open a string ending on the same line.
        var quotes: [Character] = ["\"", "'"] {
            didSet {
                let masks = MorphSyntaxHighlighter.asciiMasks(for: quotes)
                quoteLowMask = masks.low
                quoteHighMask = masks.high
            }
        }
        var quoteLowMask: UInt64 = (1 << 34) | (1 << 39) // '"' (34), '\'' (39)
        var quoteHighMask: UInt64 = 0
        /// Delimiters of strings that may run over several lines, with whether a backslash escapes in them.
        var multilineStrings: [(delimiter: String, escapes: Bool)] = [] {
            didSet {
                multilineStringChars = multilineStrings.map { (raw: $0.delimiter, delimiter: Array($0.delimiter), escapes: $0.escapes) }
            }
        }
        var multilineStringChars: [(raw: String, delimiter: [Character], escapes: Bool)] = []
        var capitalizedAreTypes = false
        var caseInsensitiveKeywords = false
        /// A `#` only starts a comment at the start of a line or after a blank, as in shell and YAML.
        var hashCommentNeedsBlank = false
        /// Characters an identifier may also contain, such as `-` in CSS or `$` in JavaScript.
        var extraIdentifierCharacters: Set<Character> = [] {
            didSet {
                let masks = MorphSyntaxHighlighter.asciiMasks(for: extraIdentifierCharacters)
                extraIdentLowMask = masks.low
                extraIdentHighMask = masks.high
                allowsDollarStart = extraIdentifierCharacters.contains("$")
            }
        }
        var extraIdentLowMask: UInt64 = 0
        var extraIdentHighMask: UInt64 = 0
        var allowsDollarStart = false
        /// A prefix that marks an attribute or decorator, such as `@` in Swift and Python.
        var attributePrefix: Character?
        /// `$name` and `${...}` read as variables.
        var dollarVariables = false
        /// An identifier or string followed by `:` reads as a key.
        var keysBeforeColon = false
        /// `'a` reads as a lifetime unless it closes as a character literal.
        var rustLifetimes = false
        /// `<name` and `</name` read as tags and `name=` as attributes.
        var markupTags = false
        /// `#abc` reads as a color.
        var hashColors = false
    }

    private static let cStyleComments: (lineComments: [String], blockComment: (open: String, close: String)) = (["//"], ("/*", "*/"))

    private static let specs: [String: Spec] = {
        var map: [String: Spec] = [:]

        var swift = Spec()
        swift.keywords = [
            "associatedtype", "class", "deinit", "enum", "extension", "fileprivate", "func", "import", "init", "inout",
            "internal", "let", "open", "operator", "private", "precedencegroup", "protocol", "public", "rethrows",
            "static", "struct", "subscript", "typealias", "var", "break", "case", "catch", "continue", "default", "defer",
            "do", "else", "fallthrough", "for", "guard", "if", "in", "repeat", "return", "throw", "switch", "where",
            "while", "as", "is", "nil", "self", "Self", "super", "throws", "true", "false", "try", "async", "await",
            "actor", "nonisolated", "isolated", "some", "any", "final", "lazy", "mutating", "nonmutating", "override",
            "required", "convenience", "weak", "unowned", "willSet", "didSet", "get", "set", "consuming", "borrowing",
            "sending", "package", "macro",
        ]
        swift.types = ["Int", "Double", "Float", "String", "Bool", "Character", "Void", "Any", "AnyObject", "Never"]
        swift.lineComments = cStyleComments.lineComments
        swift.blockComment = cStyleComments.blockComment
        swift.quotes = ["\""]
        swift.multilineStrings = [("\"\"\"", true)]
        swift.capitalizedAreTypes = true
        swift.attributePrefix = "@"
        map["swift"] = swift

        var go = Spec()
        go.keywords = [
            "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "for", "func", "go",
            "goto", "if", "import", "interface", "map", "package", "range", "return", "select", "struct", "switch",
            "type", "var", "nil", "true", "false", "iota",
        ]
        go.types = [
            "bool", "byte", "complex64", "complex128", "error", "float32", "float64", "int", "int8", "int16", "int32",
            "int64", "rune", "string", "uint", "uint8", "uint16", "uint32", "uint64", "uintptr", "any",
        ]
        go.lineComments = cStyleComments.lineComments
        go.blockComment = cStyleComments.blockComment
        go.multilineStrings = [("`", false)]
        go.capitalizedAreTypes = false
        map["go"] = go

        var javascript = Spec()
        javascript.keywords = [
            "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete", "do", "else",
            "export", "extends", "finally", "for", "function", "if", "import", "in", "instanceof", "let", "new", "return",
            "super", "switch", "this", "throw", "try", "typeof", "var", "void", "while", "with", "yield", "async",
            "await", "of", "static", "get", "set", "from", "as", "null", "undefined", "true", "false",
        ]
        javascript.types = ["Array", "Object", "String", "Number", "Boolean", "Promise", "Map", "Set", "Date", "Error"]
        javascript.lineComments = cStyleComments.lineComments
        javascript.blockComment = cStyleComments.blockComment
        javascript.multilineStrings = [("`", true)]
        javascript.capitalizedAreTypes = true
        javascript.extraIdentifierCharacters = ["$"]
        javascript.attributePrefix = "@"
        map["javascript"] = javascript

        var typescript = javascript
        typescript.keywords.formUnion([
            "interface", "type", "enum", "implements", "namespace", "declare", "readonly", "private", "protected",
            "public", "abstract", "keyof", "infer", "is", "satisfies", "unique", "asserts", "override",
        ])
        typescript.types.formUnion(["string", "number", "boolean", "unknown", "never", "any", "object", "symbol", "bigint", "Record", "Partial"])
        map["typescript"] = typescript

        var python = Spec()
        python.keywords = [
            "False", "None", "True", "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del",
            "elif", "else", "except", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda",
            "nonlocal", "not", "or", "pass", "raise", "return", "try", "while", "with", "yield", "match", "case", "self",
        ]
        python.types = ["int", "float", "str", "bool", "list", "dict", "set", "tuple", "bytes", "object", "type"]
        python.lineComments = ["#"]
        python.multilineStrings = [("\"\"\"", true), ("'''", true)]
        python.capitalizedAreTypes = true
        python.attributePrefix = "@"
        map["python"] = python

        var rust = Spec()
        rust.keywords = [
            "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "false", "fn",
            "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return", "self",
            "Self", "static", "struct", "super", "trait", "true", "type", "unsafe", "use", "where", "while", "macro_rules",
        ]
        rust.types = [
            "i8", "i16", "i32", "i64", "i128", "isize", "u8", "u16", "u32", "u64", "u128", "usize", "f32", "f64", "bool",
            "char", "str", "String", "Vec", "Option", "Result", "Box",
        ]
        rust.lineComments = cStyleComments.lineComments
        rust.blockComment = cStyleComments.blockComment
        rust.quotes = ["\""]
        rust.capitalizedAreTypes = true
        rust.rustLifetimes = true
        map["rust"] = rust

        var json = Spec()
        json.keywords = ["true", "false", "null"]
        json.quotes = ["\""]
        json.keysBeforeColon = true
        json.lineComments = ["//"]
        json.blockComment = cStyleComments.blockComment
        map["json"] = json

        var yaml = Spec()
        yaml.keywords = ["true", "false", "null", "yes", "no", "on", "off", "~"]
        yaml.lineComments = ["#"]
        yaml.hashCommentNeedsBlank = true
        yaml.keysBeforeColon = true
        yaml.extraIdentifierCharacters = ["-", "."]
        map["yaml"] = yaml

        var shell = Spec()
        shell.keywords = [
            "if", "then", "else", "elif", "fi", "case", "esac", "for", "while", "until", "do", "done", "in", "function",
            "select", "return", "exit", "export", "local", "readonly", "unset", "set", "source", "alias", "echo", "cd",
            "eval", "exec", "shift", "trap", "true", "false", "sudo",
        ]
        shell.lineComments = ["#"]
        shell.hashCommentNeedsBlank = true
        shell.dollarVariables = true
        shell.extraIdentifierCharacters = ["-"]
        map["shell"] = shell

        var sql = Spec()
        sql.keywords = [
            "select", "from", "where", "and", "or", "not", "insert", "into", "values", "update", "set", "delete",
            "create", "table", "index", "view", "drop", "alter", "add", "column", "primary", "key", "foreign",
            "references", "join", "left", "right", "inner", "outer", "full", "cross", "on", "as", "group", "by", "order",
            "having", "limit", "offset", "union", "all", "distinct", "case", "when", "then", "else", "end", "is", "null",
            "in", "exists", "between", "like", "asc", "desc", "default", "unique", "check", "constraint", "if",
            "virtual", "using", "with", "returning", "begin", "commit", "rollback", "transaction", "true", "false",
            "replace", "conflict", "do", "nothing", "trigger", "pragma",
        ]
        sql.types = [
            "int", "integer", "bigint", "smallint", "text", "varchar", "char", "boolean", "real", "float", "double",
            "numeric", "decimal", "date", "timestamp", "timestamptz", "json", "jsonb", "blob", "uuid", "serial",
        ]
        sql.caseInsensitiveKeywords = true
        sql.lineComments = ["--"]
        sql.blockComment = cStyleComments.blockComment
        sql.quotes = ["'", "\""]
        map["sql"] = sql

        var html = Spec()
        html.blockComment = ("<!--", "-->")
        html.markupTags = true
        html.extraIdentifierCharacters = ["-", ":"]
        html.keywords = []
        map["html"] = html

        var css = Spec()
        css.blockComment = cStyleComments.blockComment
        css.keysBeforeColon = true
        css.hashColors = true
        css.extraIdentifierCharacters = ["-"]
        css.keywords = ["important", "inherit", "initial", "unset", "none", "auto"]
        css.attributePrefix = "@"
        map["css"] = css

        // Languages this highlighter has no keywords for still get comments, strings and numbers.
        var generic = Spec()
        generic.lineComments = ["//", "#"]
        generic.hashCommentNeedsBlank = true
        generic.blockComment = cStyleComments.blockComment
        generic.capitalizedAreTypes = true
        map["generic"] = generic
        return map
    }()

    // Fast 128-entry ASCII classification table (eliminates `Set<Character>` hashing and ICU lookups in the lexer loop).
    private static let asciiFlagLetter: UInt8 = 1 << 0
    private static let asciiFlagDigit: UInt8 = 1 << 1
    private static let asciiFlagHex: UInt8 = 1 << 2
    private static let asciiFlagOperator: UInt8 = 1 << 3
    private static let asciiFlagIdentStart: UInt8 = 1 << 4 // A-Z, a-z, '_'
    private static let asciiFlagIdentPart: UInt8 = 1 << 5  // A-Z, a-z, 0-9, '_'

    private static let asciiTable: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 128)
        for v in 0x41...0x5A { // A-Z
            table[v] |= asciiFlagLetter | asciiFlagIdentStart | asciiFlagIdentPart
        }
        for v in 0x61...0x7A { // a-z
            table[v] |= asciiFlagLetter | asciiFlagIdentStart | asciiFlagIdentPart
        }
        for v in 0x30...0x39 { // 0-9
            table[v] |= asciiFlagDigit | asciiFlagHex | asciiFlagIdentPart
        }
        for v in 0x41...0x46 { // A-F
            table[v] |= asciiFlagHex
        }
        for v in 0x61...0x66 { // a-f
            table[v] |= asciiFlagHex
        }
        table[0x5F] |= asciiFlagIdentStart | asciiFlagIdentPart // '_'
        for b in "+-*/%=<>!&|^~?:".utf8 {
            table[Int(b)] |= asciiFlagOperator
        }
        return table
    }()

    private static func asciiMasks<S: Sequence>(for chars: S) -> (low: UInt64, high: UInt64) where S.Element == Character {
        var low: UInt64 = 0
        var high: UInt64 = 0
        for ch in chars {
            guard let v = ch.asciiValue else { continue }
            if v < 64 {
                low |= (UInt64(1) << UInt64(v))
            } else if v < 128 {
                high |= (UInt64(1) << UInt64(v - 64))
            }
        }
        return (low, high)
    }

    @inline(__always)
    private static func asciiMaskContains(_ value: UInt8, low: UInt64, high: UInt64) -> Bool {
        if value < 64 {
            return (low & (UInt64(1) << UInt64(value))) != 0
        }
        if value < 128 {
            return (high & (UInt64(1) << UInt64(value - 64))) != 0
        }
        return false
    }

    @inline(__always)
    private static func isOperatorCharacter(_ c: Character) -> Bool {
        guard let v = c.asciiValue else { return false }
        return (asciiTable[Int(v)] & asciiFlagOperator) != 0
    }

    @inline(__always)
    private static func isASCIIDigit(_ c: Character) -> Bool {
        guard let v = c.asciiValue else { return false }
        return (asciiTable[Int(v)] & asciiFlagDigit) != 0
    }

    @inline(__always)
    private static func isASCIIHexDigit(_ c: Character) -> Bool {
        guard let v = c.asciiValue else { return false }
        return (asciiTable[Int(v)] & asciiFlagHex) != 0
    }

    // MARK: - Incremental & Line Tokenizing

    /// Carry-over lexical state across line boundaries (open block comments and multiline strings),
    /// enabling O(line length) incremental tokenization for streaming code blocks.
    public struct LexerState: Equatable, Sendable {
        internal enum Carry: Equatable, Sendable {
            case none
            case blockComment
            case string(delimiter: String, escapes: Bool)
        }

        internal var carry: Carry

        public static let initial = LexerState()

        public init() {
            self.carry = .none
        }

        internal init(carry: Carry) {
            self.carry = carry
        }
    }

    /// Cached line-by-line tokenization snapshot used by `tokenizeIncremental(_:language:previous:)`
    /// to reuse unchanged prefix lines in O(changed lines) instead of re-lexing the entire code block.
    public struct IncrementalState: Equatable, Sendable {
        public let normalizedLanguage: String
        public let lineCount: Int
        internal let lines: [String]
        internal let tokens: [[SyntaxToken]]
        internal let endStates: [LexerState]
        internal let fellBackToPlain: Bool
    }

    /// Upper byte bound for full lexical tokenization so huge minified bundles or multi-MB pastes stay responsive.
    private static let maxLexedBytes = 512 * 1024
    private static let maxLexedLineBytes = 16 * 1024

    private static func normalizeLanguage(_ language: String?) -> String {
        guard let language, !language.isEmpty else { return "plain" }
        let lower = language.lowercased()
        return aliases[lower] ?? lower
    }

    private static func splitLines(_ code: String) -> [String] {
        var lines: [String] = []
        let utf8 = code.utf8
        lines.reserveCapacity(max(1, utf8.count / 48))
        var start = utf8.startIndex
        var idx = start
        while idx < utf8.endIndex {
            if utf8[idx] == 0x0A { // '\n'
                var end = idx
                if end > start {
                    let prev = utf8.index(before: end)
                    if utf8[prev] == 0x0D { // '\r'
                        end = prev
                    }
                }
                lines.append(String(decoding: utf8[start..<end], as: UTF8.self))
                idx = utf8.index(after: idx)
                start = idx
            } else {
                idx = utf8.index(after: idx)
            }
        }
        if start < utf8.endIndex {
            var end = utf8.endIndex
            let prev = utf8.index(before: end)
            if utf8[prev] == 0x0D {
                end = prev
            }
            lines.append(String(decoding: utf8[start..<end], as: UTF8.self))
        } else if lines.isEmpty {
            lines.append("")
        }
        return lines
    }

    /// Tokenizes a single line (without trailing newline) using and updating carry-over `LexerState`.
    public static func tokenizeLine(
        _ line: Substring,
        language: String?,
        state: inout LexerState
    ) -> [SyntaxToken] {
        let normalized = normalizeLanguage(language)
        if normalized == "plain" || normalized.isEmpty {
            state = .initial
            return line.isEmpty ? [] : [SyntaxToken(text: String(line), kind: .plain)]
        }
        if normalized == "diff" {
            state = .initial
            return diffLine(String(line))
        }
        if normalized == "markdown" {
            state = .initial
            return markdownLine(String(line))
        }
        if line.utf8.count > maxLexedLineBytes {
            state = .initial
            return [SyntaxToken(text: String(line), kind: .plain)]
        }
        let spec = specs[normalized] ?? specs["generic"]!
        var lexer = Lexer(spec: spec, carry: state.carry)
        let tokens = lexer.line(line)
        state.carry = lexer.carry
        return tokens
    }

    /// Incrementally tokenizes `code`, reusing already-lexed prefix lines from `previous` whenever their UTF-8
    /// bytes match, and lexing only the modified last line and newly appended lines.
    public static func tokenizeIncremental(
        _ code: String,
        language: String?,
        previous: IncrementalState?
    ) -> (lines: [[SyntaxToken]], state: IncrementalState) {
        let newLines = splitLines(code)
        let normalized = normalizeLanguage(language)

        if normalized == "plain" || normalized.isEmpty {
            let tokens = newLines.map { $0.isEmpty ? [] : [SyntaxToken(text: $0, kind: .plain)] }
            let state = IncrementalState(
                normalizedLanguage: normalized,
                lineCount: newLines.count,
                lines: newLines,
                tokens: tokens,
                endStates: Array(repeating: .initial, count: newLines.count),
                fellBackToPlain: false
            )
            return (tokens, state)
        }
        if normalized == "diff" {
            let tokens = newLines.map(diffLine)
            let state = IncrementalState(
                normalizedLanguage: normalized,
                lineCount: newLines.count,
                lines: newLines,
                tokens: tokens,
                endStates: Array(repeating: .initial, count: newLines.count),
                fellBackToPlain: false
            )
            return (tokens, state)
        }
        if normalized == "markdown" {
            let tokens = newLines.map(markdownLine)
            let state = IncrementalState(
                normalizedLanguage: normalized,
                lineCount: newLines.count,
                lines: newLines,
                tokens: tokens,
                endStates: Array(repeating: .initial, count: newLines.count),
                fellBackToPlain: false
            )
            return (tokens, state)
        }
        if code.utf8.count > maxLexedBytes {
            let tokens = newLines.map { $0.isEmpty ? [] : [SyntaxToken(text: $0, kind: .plain)] }
            let state = IncrementalState(
                normalizedLanguage: normalized,
                lineCount: newLines.count,
                lines: newLines,
                tokens: tokens,
                endStates: Array(repeating: .initial, count: newLines.count),
                fellBackToPlain: true
            )
            return (tokens, state)
        }

        let spec = specs[normalized] ?? specs["generic"]!
        var commonPrefix = 0
        if let prev = previous, prev.normalizedLanguage == normalized, !prev.fellBackToPlain {
            let limit = min(prev.lines.count, newLines.count)
            while commonPrefix < limit, prev.lines[commonPrefix].isByteEqual(to: newLines[commonPrefix]) {
                commonPrefix += 1
            }
        }

        var resultTokens: [[SyntaxToken]] = []
        var resultStates: [LexerState] = []
        resultTokens.reserveCapacity(newLines.count)
        resultStates.reserveCapacity(newLines.count)

        var startCarry: LexerState.Carry = .none
        if let prev = previous, commonPrefix > 0 {
            resultTokens.append(contentsOf: prev.tokens[0..<commonPrefix])
            resultStates.append(contentsOf: prev.endStates[0..<commonPrefix])
            startCarry = prev.endStates[commonPrefix - 1].carry
        }

        var lexer = Lexer(spec: spec, carry: startCarry)
        for idx in commonPrefix..<newLines.count {
            let line = newLines[idx]
            if line.utf8.count > maxLexedLineBytes {
                lexer.resetCarry()
                resultTokens.append([SyntaxToken(text: line, kind: .plain)])
                resultStates.append(.initial)
            } else {
                resultTokens.append(lexer.line(line[...]))
                resultStates.append(LexerState(carry: lexer.carry))
            }
        }

        let state = IncrementalState(
            normalizedLanguage: normalized,
            lineCount: newLines.count,
            lines: newLines,
            tokens: resultTokens,
            endStates: resultStates,
            fellBackToPlain: false
        )
        return (resultTokens, state)
    }

    /// The tokens of each line of code, in order. A trailing newline does not make an extra empty line. Comments and
    /// strings that run over several lines carry over to the next ones.
    public static func tokenize(_ code: String, language: String?) -> [[SyntaxToken]] {
        let lines = splitLines(code)
        let normalized = normalizeLanguage(language)
        if normalized == "plain" || normalized.isEmpty {
            return lines.map { $0.isEmpty ? [] : [SyntaxToken(text: $0, kind: .plain)] }
        }
        if normalized == "diff" {
            return lines.map(diffLine)
        }
        if normalized == "markdown" {
            return lines.map(markdownLine)
        }
        if code.utf8.count > maxLexedBytes {
            return lines.map { $0.isEmpty ? [] : [SyntaxToken(text: $0, kind: .plain)] }
        }
        let spec = specs[normalized] ?? specs["generic"]!
        var lexer = Lexer(spec: spec)
        return lines.map { line in
            if line.utf8.count > maxLexedLineBytes {
                lexer.resetCarry()
                return [SyntaxToken(text: line, kind: .plain)]
            }
            return lexer.line(line[...])
        }
    }

    private static func diffLine(_ line: String) -> [SyntaxToken] {
        guard !line.isEmpty else { return [] }
        let kind: SyntaxTokenKind
        if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("@@") || line.hasPrefix("diff ")
            || line.hasPrefix("index ") || line.hasPrefix("new file mode") || line.hasPrefix("deleted file mode")
            || line.hasPrefix("similarity index") || line.hasPrefix("rename ") || line.hasPrefix("\\ No newline") {
            kind = .diffHeader
        } else if line.hasPrefix("+") {
            kind = .diffAdd
        } else if line.hasPrefix("-") {
            kind = .diffRemove
        } else {
            kind = .plain
        }
        return [SyntaxToken(text: line, kind: kind)]
    }

    private static func markdownLine(_ line: String) -> [SyntaxToken] {
        guard !line.isEmpty else { return [] }
        let trimmed = line.drop(while: { $0 == " " })
        if trimmed.hasPrefix("#") {
            return [SyntaxToken(text: line, kind: .keyword)]
        }
        if trimmed.hasPrefix(">") {
            return [SyntaxToken(text: line, kind: .comment)]
        }
        if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
            return [SyntaxToken(text: line, kind: .string)]
        }
        return [SyntaxToken(text: line, kind: .plain)]
    }

    /// Scans lines one after another, keeping an open block comment or multi-line string between them.
    private struct Lexer {
        let spec: Spec
        var carry: LexerState.Carry
        private var tokens: [SyntaxToken] = []
        private var currentChars: [Character] = []
        private var pendingRange: Range<Int>?
        private var pendingKind: SyntaxTokenKind = .plain

        init(spec: Spec, carry: LexerState.Carry = .none) {
            self.spec = spec
            self.carry = carry
        }

        mutating func resetCarry() {
            carry = .none
        }

        mutating func line(_ text: Substring) -> [SyntaxToken] {
            guard !text.isEmpty else { return [] }
            tokens = []
            pendingRange = nil
            let chars = Array(text)
            currentChars = chars
            var i = 0
            switch carry {
            case .none:
                break
            case .blockComment:
                i = scanBlockCommentBody(chars, from: 0)
            case let .string(delimiter, escapes):
                let delimChars = spec.multilineStringChars.first(where: { $0.raw == delimiter })?.delimiter ?? Array(delimiter)
                i = scanMultilineStringBody(chars, from: 0, start: 0, delimiter: delimChars, escapes: escapes)
            }
            while i < chars.count {
                i = scanToken(chars, at: i)
            }
            flushPending()
            currentChars = []
            return tokens
        }

        private mutating func flushPending() {
            guard let range = pendingRange else { return }
            tokens.append(SyntaxToken(text: String(currentChars[range]), kind: pendingKind))
            pendingRange = nil
        }

        private mutating func emit(_ slice: ArraySlice<Character>, _ kind: SyntaxTokenKind) {
            guard !slice.isEmpty else { return }
            if let range = pendingRange, pendingKind == kind, range.upperBound == slice.startIndex {
                pendingRange = range.lowerBound..<slice.endIndex
                return
            }
            flushPending()
            pendingRange = slice.startIndex..<slice.endIndex
            pendingKind = kind
        }

        private static func matches(_ chars: [Character], _ at: Int, _ pattern: [Character]) -> Bool {
            guard !pattern.isEmpty, at + pattern.count <= chars.count else { return false }
            for (offset, character) in pattern.enumerated() where chars[at + offset] != character {
                return false
            }
            return true
        }

        @inline(__always)
        private func isIdentifierStart(_ c: Character) -> Bool {
            if let v = c.asciiValue {
                return (MorphSyntaxHighlighter.asciiTable[Int(v)] & MorphSyntaxHighlighter.asciiFlagIdentStart) != 0
                    || (v == 0x24 && spec.allowsDollarStart)
            }
            return c.isLetter
        }

        @inline(__always)
        private func isIdentifierPart(_ c: Character) -> Bool {
            if let v = c.asciiValue {
                return (MorphSyntaxHighlighter.asciiTable[Int(v)] & MorphSyntaxHighlighter.asciiFlagIdentPart) != 0
                    || MorphSyntaxHighlighter.asciiMaskContains(v, low: spec.extraIdentLowMask, high: spec.extraIdentHighMask)
            }
            return c.isLetter || c.isNumber || spec.extraIdentifierCharacters.contains(c)
        }

        @inline(__always)
        private func isQuote(_ c: Character) -> Bool {
            guard let v = c.asciiValue else { return spec.quotes.contains(c) }
            return MorphSyntaxHighlighter.asciiMaskContains(v, low: spec.quoteLowMask, high: spec.quoteHighMask)
        }

        private mutating func scanToken(_ chars: [Character], at start: Int) -> Int {
            let c = chars[start]

            if c == " " || c == "\t" {
                var end = start
                while end < chars.count, chars[end] == " " || chars[end] == "\t" { end += 1 }
                emit(chars[start..<end], .plain)
                return end
            }

            // Comments.
            if let openChars = spec.blockCommentOpenChars, Self.matches(chars, start, openChars) {
                emit(chars[start..<(start + openChars.count)], .comment)
                carry = .blockComment
                return scanBlockCommentBody(chars, from: start + openChars.count)
            }
            for marker in spec.lineCommentChars where Self.matches(chars, start, marker.chars) {
                if marker.raw == "#", spec.hashCommentNeedsBlank, start > 0, chars[start - 1] != " ", chars[start - 1] != "\t" {
                    continue
                }
                if marker.raw == "#", spec.dollarVariables, start > 0, chars[start - 1] == "$" {
                    continue
                }
                emit(chars[start...], .comment)
                return chars.count
            }

            // Strings.
            for entry in spec.multilineStringChars where Self.matches(chars, start, entry.delimiter) {
                carry = .string(delimiter: entry.raw, escapes: entry.escapes)
                return scanMultilineStringBody(chars, from: start + entry.delimiter.count, start: start, delimiter: entry.delimiter, escapes: entry.escapes)
            }
            if spec.rustLifetimes, c == "'" {
                return scanRustQuote(chars, at: start)
            }
            if isQuote(c) {
                return scanString(chars, at: start, quote: c)
            }

            // Numbers, including .5 and colors such as #fff.
            if MorphSyntaxHighlighter.isASCIIDigit(c) || (c == "." && start + 1 < chars.count && MorphSyntaxHighlighter.isASCIIDigit(chars[start + 1])
                && (start == 0 || !isIdentifierPart(chars[start - 1]))) {
                return scanNumber(chars, at: start)
            }
            if spec.hashColors, c == "#", start + 1 < chars.count, MorphSyntaxHighlighter.isASCIIHexDigit(chars[start + 1]) {
                var end = start + 1
                while end < chars.count, MorphSyntaxHighlighter.isASCIIHexDigit(chars[end]) { end += 1 }
                emit(chars[start..<end], .number)
                return end
            }

            // Variables and attributes.
            if spec.dollarVariables, c == "$", start + 1 < chars.count {
                return scanDollar(chars, at: start)
            }
            if let prefix = spec.attributePrefix, c == prefix, start + 1 < chars.count, isIdentifierStart(chars[start + 1]) {
                var end = start + 1
                while end < chars.count, isIdentifierPart(chars[end]) { end += 1 }
                emit(chars[start..<end], .keyword)
                return end
            }

            // Markup tags.
            if spec.markupTags, c == "<" {
                var end = start + 1
                if end < chars.count, chars[end] == "/" || chars[end] == "!" || chars[end] == "?" { end += 1 }
                emit(chars[start..<end], .operator)
                if end < chars.count, isIdentifierStart(chars[end]) {
                    let nameStart = end
                    while end < chars.count, isIdentifierPart(chars[end]) { end += 1 }
                    emit(chars[nameStart..<end], .keyword)
                }
                return end
            }

            if isIdentifierStart(c) {
                var end = start
                while end < chars.count, isIdentifierPart(chars[end]) { end += 1 }
                // A key may not end in characters that only continue keys, such as YAML's "-".
                emit(chars[start..<end], classify(chars, start: start, end: end))
                return end
            }

            if MorphSyntaxHighlighter.isOperatorCharacter(c) {
                var end = start
                while end < chars.count, MorphSyntaxHighlighter.isOperatorCharacter(chars[end]) {
                    // A comment marker right after an operator still starts a comment.
                    if end > start, let openChars = spec.blockCommentOpenChars, Self.matches(chars, end, openChars) { break }
                    if end > start, spec.lineCommentChars.contains(where: { Self.matches(chars, end, $0.chars) }) { break }
                    end += 1
                }
                emit(chars[start..<end], .operator)
                return end
            }

            emit(chars[start...start], .plain)
            return start + 1
        }

        private func classify(_ chars: [Character], start: Int, end: Int) -> SyntaxTokenKind {
            let word = String(chars[start..<end])
            let lookup = spec.caseInsensitiveKeywords ? word.lowercased() : word
            var next = end
            while next < chars.count, chars[next] == " " || chars[next] == "\t" { next += 1 }
            let nextChar: Character? = next < chars.count ? chars[next] : nil
            var previous = start - 1
            while previous >= 0, chars[previous] == " " || chars[previous] == "\t" { previous -= 1 }
            let previousChar: Character? = previous >= 0 ? chars[previous] : nil

            if spec.markupTags {
                return nextChar == "=" ? .property : .plain
            }
            if spec.keysBeforeColon, nextChar == ":", !(next + 1 < chars.count && chars[next + 1] == ":") {
                return .property
            }
            if spec.keywords.contains(lookup) {
                return .keyword
            }
            if spec.types.contains(lookup) {
                return .type
            }
            if previousChar == "." {
                return nextChar == "(" ? .function : .property
            }
            if nextChar == "(" {
                return .function
            }
            if spec.capitalizedAreTypes, let first = word.first, first.isUppercase, word.count > 1 || first.isLetter {
                return .type
            }
            return .plain
        }

        private mutating func scanBlockCommentBody(_ chars: [Character], from start: Int) -> Int {
            guard let close = spec.blockCommentCloseChars else { return chars.count }
            var i = start
            while i < chars.count {
                if Self.matches(chars, i, close) {
                    let end = i + close.count
                    emit(chars[start..<end], .comment)
                    carry = .none
                    return end
                }
                i += 1
            }
            emit(chars[start...], .comment)
            return chars.count
        }

        private mutating func scanMultilineStringBody(
            _ chars: [Character],
            from bodyStart: Int,
            start: Int,
            delimiter: [Character],
            escapes: Bool
        ) -> Int {
            var i = bodyStart
            while i < chars.count {
                if escapes, chars[i] == "\\" {
                    i += 2
                    continue
                }
                if Self.matches(chars, i, delimiter) {
                    let end = i + delimiter.count
                    emit(chars[start..<end], .string)
                    carry = .none
                    return end
                }
                i += 1
            }
            emit(chars[start...], .string)
            return chars.count
        }

        private mutating func scanString(_ chars: [Character], at start: Int, quote: Character) -> Int {
            var i = start + 1
            var end = chars.count
            while i < chars.count {
                if chars[i] == "\\" {
                    i += 2
                    continue
                }
                if chars[i] == quote {
                    end = i + 1
                    break
                }
                i += 1
            }
            end = min(end, chars.count)
            var kind: SyntaxTokenKind = .string
            if spec.keysBeforeColon {
                var next = end
                while next < chars.count, chars[next] == " " || chars[next] == "\t" { next += 1 }
                if next < chars.count, chars[next] == ":" {
                    kind = .property
                }
            }
            emit(chars[start..<end], kind)
            return end
        }

        /// `'x'` and `'\n'` are characters; `'a` in `&'a str` is a lifetime.
        private mutating func scanRustQuote(_ chars: [Character], at start: Int) -> Int {
            var i = start + 1
            if i < chars.count, chars[i] == "\\" {
                i += 2
                while i < chars.count, chars[i] != "'", i - start < 12 { i += 1 }
                if i < chars.count, chars[i] == "'" {
                    emit(chars[start...i], .string)
                    return i + 1
                }
            } else if i + 1 < chars.count, chars[i + 1] == "'" {
                emit(chars[start...(i + 1)], .string)
                return i + 2
            }
            var end = start + 1
            while end < chars.count, isIdentifierPart(chars[end]) { end += 1 }
            emit(chars[start..<end], end > start + 1 ? .type : .plain)
            return end
        }

        private mutating func scanNumber(_ chars: [Character], at start: Int) -> Int {
            var end = start
            if chars[start] == "0", start + 1 < chars.count, "xXoObB".contains(chars[start + 1]) {
                end = start + 2
                while end < chars.count, chars[end].isHexDigit || chars[end] == "_" { end += 1 }
            } else {
                while end < chars.count {
                    let c = chars[end]
                    if c.isASCII, c.isNumber || c == "_" {
                        end += 1
                    } else if c == ".", end + 1 < chars.count, chars[end + 1].isASCII, chars[end + 1].isNumber {
                        end += 1
                    } else if c == "e" || c == "E", end + 1 < chars.count,
                              chars[end + 1].isNumber || ((chars[end + 1] == "+" || chars[end + 1] == "-") && end + 2 < chars.count && chars[end + 2].isNumber) {
                        end += 2
                    } else {
                        break
                    }
                }
            }
            // Units and suffixes such as 10px, 1.5f, 42u64.
            while end < chars.count, chars[end].isLetter || chars[end] == "%" { end += 1 }
            emit(chars[start..<end], .number)
            return end
        }

        private mutating func scanDollar(_ chars: [Character], at start: Int) -> Int {
            var end = start + 1
            if chars[end] == "{" {
                while end < chars.count, chars[end] != "}" { end += 1 }
                end = min(end + 1, chars.count)
            } else if chars[end] == "(" {
                emit(chars[start...end], .operator)
                return end + 1
            } else if chars[end].isLetter || chars[end] == "_" {
                while end < chars.count, chars[end].isLetter || chars[end].isNumber || chars[end] == "_" { end += 1 }
            } else {
                // $1, $?, $#, $@ and the like.
                end += 1
            }
            emit(chars[start..<end], .property)
            return end
        }
    }
}
