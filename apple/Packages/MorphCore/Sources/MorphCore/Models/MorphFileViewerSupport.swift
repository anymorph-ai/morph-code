import Foundation
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

/// Viewer presentation category for files opened from conversations, steps, artifacts, or the workspace file tree.
public enum MorphFileViewerKind: String, Equatable, Sendable {
    case pdf
    case image
    case markdown
    case html
    case svg
    case quickLook
    case codeOrText
    case binary
}

/// Pure file-type classification, content sniffing, and local path resolution helpers shared across platforms.
public enum MorphFileViewerSupport {
    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "bmp", "tif", "tiff", "ico", "avif",
    ]

    private static let markdownExtensions: Set<String> = [
        "md", "markdown", "mdx",
    ]

    private static let htmlExtensions: Set<String> = [
        "html", "htm",
    ]

    private static let quickLookExtensions: Set<String> = [
        // Office / iWork / rich documents
        "doc", "docx", "xls", "xlsx", "ppt", "pptx",
        "pages", "numbers", "key", "rtf", "rtfd",
        "odt", "ods", "odp", "epub",
        // Audio / video
        "mp4", "mov", "m4v", "webm", "mp3", "m4a", "wav", "aac", "flac", "aiff",
        // 3D
        "usdz", "reality",
    ]

    private static let quickLookMimePrefixes: [String] = [
        "audio/", "video/",
        "application/vnd.openxmlformats-officedocument.",
        "application/vnd.ms-",
        "application/msword",
        "application/rtf",
        "application/epub+zip",
        "application/vnd.apple.",
    ]

    private static let codeOrTextExtensions: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "mts", "cts",
        "go", "py", "pyi", "rs", "rb", "java", "kt", "kts", "scala",
        "c", "h", "cc", "cpp", "cxx", "hpp", "hh", "m", "mm", "cs", "php",
        "sh", "bash", "zsh", "fish", "ps1", "bat", "cmd",
        "sql", "json", "jsonl", "ndjson", "jsonc", "yaml", "yml", "toml", "xml", "plist", "xcconfig",
        "css", "scss", "sass", "less", "csv", "tsv", "txt", "log",
        "env", "ini", "cfg", "conf", "properties", "lock", "diff", "patch",
        "tf", "tfvars", "hcl", "proto", "graphql", "gql", "vue", "svelte", "astro",
        "tex", "bib", "r", "lua", "ex", "exs", "erl", "clj", "zig", "nim", "dart",
        "dockerfile", "makefile", "cmake", "gradle", "entitlements", "strings", "pbxproj",
    ]

    private static let knownTextFileNames: Set<String> = [
        "makefile", "dockerfile", "procfile", "gemfile", "rakefile", "podfile", "brewfile",
        "vagrantfile", "caddyfile", "justfile", "license", "readme", "changelog", "authors",
        "codeowners", ".gitignore", ".gitattributes", ".dockerignore", ".editorconfig",
        ".npmrc", ".nvmrc", ".prettierrc", ".eslintrc", ".env",
    ]

    private static let lineFragmentPattern = try? NSRegularExpression(pattern: #"^L(\d+)(?:-L?\d+)?$"#)
    private static let trailingLinePattern = try? NSRegularExpression(pattern: #"^(.+?):(\d+)(?::\d+)?$"#)

    /// Classifies a file from its filename/path and optional MIME type before bytes are loaded.
    public static func classify(
        name: String,
        path: String?,
        mimeType: String?,
        hasInlineText: Bool = false
    ) -> MorphFileViewerKind {
        let candidate = (path?.isEmpty == false ? path! : name)
        let lastComponent = (candidate as NSString).lastPathComponent.lowercased()
        let ext = (candidate as NSString).pathExtension.lowercased()
        let mime = mimeType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        if mime == "application/pdf" || ext == "pdf" {
            return .pdf
        }
        if mime == "image/svg+xml" || ext == "svg" {
            return .svg
        }
        if mime == "text/html" || htmlExtensions.contains(ext) {
            return .html
        }
        if mime.hasPrefix("image/") || imageExtensions.contains(ext) {
            return .image
        }
        if mime == "text/markdown" || markdownExtensions.contains(ext) {
            return .markdown
        }
        if quickLookExtensions.contains(ext) || quickLookMimePrefixes.contains(where: { mime.hasPrefix($0) }) {
            return .quickLook
        }
        if mime.hasPrefix("text/")
            || mime == "application/json"
            || mime == "application/xml"
            || mime == "application/javascript"
            || mime == "application/typescript"
            || codeOrTextExtensions.contains(ext)
            || knownTextFileNames.contains(lastComponent) {
            return .codeOrText
        }
        #if canImport(UniformTypeIdentifiers)
        if !mime.isEmpty, let type = UTType(mimeType: mime), type.conforms(to: .text) {
            return .codeOrText
        }
        if !ext.isEmpty, let type = UTType(filenameExtension: ext), type.conforms(to: .text) {
            return .codeOrText
        }
        #endif
        return hasInlineText ? .codeOrText : .binary
    }

    /// Refines the viewer kind using loaded file bytes (magic headers for PDF/images and UTF-8 check for text).
    public static func refineKind(_ initial: MorphFileViewerKind, data: Data) -> MorphFileViewerKind {
        guard !data.isEmpty else { return initial }

        if isPDFData(data) {
            return .pdf
        }
        if initial != .svg && isRasterImageData(data) {
            return .image
        }

        switch initial {
        case .pdf, .image, .quickLook:
            return initial
        case .markdown, .html, .svg, .codeOrText:
            if isLikelyUTF8Text(data) {
                return initial
            }
            return .binary
        case .binary:
            if isLikelyUTF8Text(data) {
                return .codeOrText
            }
            return .binary
        }
    }

    /// Resolves ordered local filesystem candidates for a file source string (worktree first, then workspace).
    /// Returns an empty list for remote API or HTTP(S) sources.
    public static func localCandidatePaths(
        source: String,
        worktreePath: String?,
        workspacePath: String?,
        homeDirectory: String = NSHomeDirectory()
    ) -> [String] {
        var trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if trimmed.hasPrefix("/v1/") || trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return []
        }

        if trimmed.lowercased().hasPrefix("file://"), let url = URL(string: trimmed) {
            trimmed = url.path(percentEncoded: false)
        } else if trimmed.lowercased().hasPrefix("file://") {
            let stripped = String(trimmed.dropFirst("file://".count))
            let withoutFragment = stripped.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? stripped
            trimmed = withoutFragment.removingPercentEncoding ?? withoutFragment
        }

        if trimmed == "~" {
            trimmed = homeDirectory
        } else if trimmed.hasPrefix("~/") {
            let root = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
            trimmed = root + String(trimmed.dropFirst(1))
        }

        if trimmed.hasPrefix("/") {
            return [URL(fileURLWithPath: trimmed).standardizedFileURL.path]
        }

        let cleanRel = trimmed.hasPrefix("./") ? String(trimmed.dropFirst(2)) : trimmed
        guard !cleanRel.isEmpty else { return [] }

        var candidates: [String] = []
        for base in [worktreePath, workspacePath] {
            guard let base, !base.isEmpty else { continue }
            let resolved = URL(fileURLWithPath: base).appendingPathComponent(cleanRel).standardizedFileURL.path
            if !candidates.contains(resolved) {
                candidates.append(resolved)
            }
        }
        return candidates
    }

    /// Parses a `file://` URL into a clean filesystem path and optional 1-based line number, ignoring non-line fragments like `#page=5`.
    public static func parseFileURL(_ url: URL) -> (path: String, line: Int?)? {
        guard url.scheme?.lowercased() == "file" else { return nil }
        let rawPath = url.path(percentEncoded: false)
        guard !rawPath.isEmpty else { return nil }

        if let fragment = url.fragment, !fragment.isEmpty {
            let range = NSRange(fragment.startIndex..., in: fragment)
            if let match = lineFragmentPattern?.firstMatch(in: fragment, range: range),
               let lineRange = Range(match.range(at: 1), in: fragment),
               let line = Int(fragment[lineRange]) {
                return (rawPath, line)
            }
        }

        let pathRange = NSRange(rawPath.startIndex..., in: rawPath)
        if let match = trailingLinePattern?.firstMatch(in: rawPath, range: pathRange),
           let cleanRange = Range(match.range(at: 1), in: rawPath),
           let lineRange = Range(match.range(at: 2), in: rawPath),
           let line = Int(rawPath[lineRange]) {
            return (String(rawPath[cleanRange]), line)
        }

        return (rawPath, nil)
    }

    private static func isPDFData(_ data: Data) -> Bool {
        guard data.count >= 5 else { return false }
        let prefix = data.prefix(5)
        return prefix.elementsEqual([0x25, 0x50, 0x44, 0x46, 0x2D]) // "%PDF-"
    }

    private static func isRasterImageData(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let b = [UInt8](data.prefix(12))
        // PNG
        if b.count >= 8 && b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 {
            return true
        }
        // JPEG
        if b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF {
            return true
        }
        // GIF
        if b.count >= 6 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x38 {
            return true
        }
        // WebP ("RIFF....WEBP")
        if b.count >= 12
            && b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46
            && b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50 {
            return true
        }
        return false
    }

    private static func isLikelyUTF8Text(_ data: Data) -> Bool {
        // Check a prefix for NUL bytes quickly before decoding large files.
        let sample = data.prefix(8192)
        if sample.contains(0x00) {
            return false
        }
        return String(data: data, encoding: .utf8) != nil
    }
}
