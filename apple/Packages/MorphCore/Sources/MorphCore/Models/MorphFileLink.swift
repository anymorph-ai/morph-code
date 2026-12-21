import Foundation

/// File references in answers and quotes: inline code like `src/foo.ts:42` and Markdown links like
/// `[file.go:42](/abs/file.go:42)` or `[timers.go](apps/executor/timers.go:1221)`.
public enum MorphFileLink {
    public static let scheme = "morph-file"

    public enum LinkResolution: Equatable, Sendable {
        case space(path: String)
        case file(path: String, line: Int?)
        case discard
        case system
    }

    private static let referencePattern = try? NSRegularExpression(
        pattern: #"^((?:~|\.{1,2})?/?(?:[\w@.+-]+/)*[\w@+-][\w@.+-]*\.[A-Za-z][A-Za-z0-9]{0,9})(?::(\d+)(?::\d+)?)?$"#
    )
    private static let lineSuffixPattern = try? NSRegularExpression(
        pattern: #"^(.+?)(?::(\d+)(?::\d+)?|#L(\d+)(?:-L?\d+)?)$"#
    )
    private static let webSchemes: Set<String> = ["http", "https", "mailto", "tel", "sms", "ftp", "data"]

    public static func url(path: String, line: Int?) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "open"
        var items = [URLQueryItem(name: "path", value: path)]
        if let line {
            items.append(URLQueryItem(name: "line", value: String(line)))
        }
        components.queryItems = items
        return components.url
    }

    /// The path and line an inline code span names. Plain names such as `node.js` are left alone: a reference
    /// needs a folder or a line number.
    public static func reference(_ raw: String) -> (path: String, line: Int?)? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let range = NSRange(text.startIndex..., in: text)
        guard let match = referencePattern?.firstMatch(in: text, range: range),
              let pathRange = Range(match.range(at: 1), in: text) else { return nil }
        let path = String(text[pathRange])
        let line = Range(match.range(at: 2), in: text).flatMap { Int(text[$0]) }
        guard path.contains("/") || line != nil else { return nil }
        return (path, line)
    }

    /// The file a link opens, or nil for a web or non-file link.
    public static func location(from url: URL) -> (path: String, line: Int?)? {
        let scheme = url.scheme?.lowercased()
        if scheme == Self.scheme {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard let path = items.first(where: { $0.name == "path" })?.value, !path.isEmpty else { return nil }
            return (path, items.first(where: { $0.name == "line" })?.value.flatMap(Int.init))
        }
        if scheme == "file" {
            // A file URL keeps "#L42" (or non-line fragments like "#page=5") outside the path.
            return MorphFileViewerSupport.parseFileURL(url)
        }
        let raw = MorphFileViewerSupport.decodedLinkPath(url.absoluteString)
        if let scheme {
            // `[foo.ts:42](foo.ts:42)` parses "foo.ts" as a scheme.
            guard !webSchemes.contains(scheme), let reference = reference(raw) else { return nil }
            return reference
        }
        guard !raw.isEmpty, !raw.hasPrefix("#"), !raw.hasPrefix("?") else { return nil }
        return splitLine(raw)
    }

    /// Formats a link destination for reconstructed Markdown (e.g. when quoting a passage), preserving `path:line`
    /// while escaping whitespace and parentheses so CommonMark re-parses the destination as a clickable link.
    public static func markdownDestination(for url: URL) -> String {
        guard let location = location(from: url) else {
            return url.absoluteString
        }
        let escapedPath = escapeMarkdownDestination(location.path)
        return location.line.map { "\(escapedPath):\($0)" } ?? escapedPath
    }

    /// Decides how a clicked link should be routed without ever forwarding unopenable file links or schemeless
    /// URLs to the OS (which causes macOS Finder `-50` errors).
    public static func resolveLink(
        _ url: URL,
        canOpenSpace: Bool = false,
        canOpenFile: Bool
    ) -> LinkResolution {
        if let location = location(from: url) {
            return canOpenFile ? .file(path: location.path, line: location.line) : .discard
        }
        if url.scheme?.lowercased() == Self.scheme || url.scheme == nil {
            return .discard
        }
        return .system
    }

    /// Attaches `morph-file://` links to inline code spans that name a file reference (e.g. `src/foo.ts:42`)
    /// while leaving explicit links and plain code tokens untouched.
    public static func applyingInlineCodeFileLinks(to attributed: AttributedString) -> AttributedString {
        var result = attributed
        let runSnapshots = result.runs.map { (range: $0.range, intent: $0.inlinePresentationIntent, link: $0.link) }
        for run in runSnapshots {
            guard run.link == nil, run.intent?.contains(.code) == true else { continue }
            let text = String(result[run.range].characters)
            guard let ref = reference(text),
                  let url = url(path: ref.path, line: ref.line) else { continue }
            result[run.range].link = url
        }
        return result
    }

    private static func escapeMarkdownDestination(_ path: String) -> String {
        var out = ""
        out.reserveCapacity(path.count)
        for char in path {
            switch char {
            case " ": out += "%20"
            case "\t": out += "%09"
            case "(": out += "%28"
            case ")": out += "%29"
            case "<": out += "%3C"
            case ">": out += "%3E"
            default: out.append(char)
            }
        }
        return out
    }

    /// "/a/b.go:42", "/a/b.go:42:7" and "/a/b.go#L42" → the path and 42.
    private static func splitLine(_ raw: String) -> (path: String, line: Int?)? {
        guard !raw.isEmpty else { return nil }
        let range = NSRange(raw.startIndex..., in: raw)
        guard let match = lineSuffixPattern?.firstMatch(in: raw, range: range),
              let pathRange = Range(match.range(at: 1), in: raw) else { return (raw, nil) }
        let lineRange = Range(match.range(at: 2), in: raw) ?? Range(match.range(at: 3), in: raw)
        return (String(raw[pathRange]), lineRange.flatMap { Int(raw[$0]) })
    }
}
