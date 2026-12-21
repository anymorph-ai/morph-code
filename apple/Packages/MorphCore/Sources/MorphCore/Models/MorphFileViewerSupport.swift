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
    /// A workspace path can be overwritten between answers. Only API resources and web URLs
    /// outside the raw file endpoint may reuse bytes by source across messages.
    public static func isWorkspaceFile(_ source: String) -> Bool {
        guard source.hasPrefix("/v1/") || source.hasPrefix("https://") || source.hasPrefix("http://") else {
            return true
        }
        return URL(string: source).map(isRawFileURL) ?? false
    }

    static func isRawFileURL(_ url: URL) -> Bool {
        url.path.hasSuffix("/v1/code/files/raw")
    }

    /// These sources can serve different bytes without changing the URL. Do not keep raw bytes by source.
    /// Content-hashed artifact URLs (`?v=<hash>`) and commit-SHA GitHub blob/raw URLs are immutable and cacheable.
    public static func requiresFreshData(_ source: String) -> Bool {
        if source.hasPrefix("data:") { return false }
        if isImmutableCodeMediaSource(source) { return false }
        if isWorkspaceFile(source) { return true }
        guard let url = URL(string: source) else { return false }
        return isMutableCodeMediaURL(url) || url.scheme == "http" || url.scheme == "https"
    }

    static func isMutableCodeMediaURL(_ url: URL) -> Bool {
        if isRawFileURL(url) { return true }
        let parts = url.pathComponents
        guard parts.count >= 5 && parts.suffix(5).prefix(3).elementsEqual(["v1", "code", "artifacts"])
            && parts.last == "content" else {
            return false
        }
        // Content-hashed artifact snapshots (`?v=<hash>`) are immutable.
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
           let v = items.first(where: { $0.name == "v" })?.value,
           !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        return true
    }

    /// Returns true when the source is content-addressed and safe for long-lived memory + disk caching:
    /// either a content-hashed Morph artifact URL (`?v=<hash>`) or a commit-SHA GitHub blob/raw URL.
    public static func isImmutableCodeMediaSource(_ source: String) -> Bool {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if isImmutableGitHubCommitURL(trimmed) {
            return true
        }
        guard let comps = URLComponents(string: trimmed) else { return false }
        let pathParts = comps.path.split(separator: "/").map(String.init)
        if pathParts.count >= 5,
           pathParts.suffix(5).prefix(3).elementsEqual(["v1", "code", "artifacts"]),
           pathParts.last == "content",
           let v = comps.queryItems?.first(where: { $0.name == "v" })?.value,
           !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return false
    }

    /// Returns true for GitHub `blob`, `raw`, or `raw.githubusercontent.com` file URLs.
    public static func isGitHubRepoFileURL(_ source: String) -> Bool {
        parseGitHubRepoFileRef(source) != nil
    }

    /// Returns true when a GitHub repo file URL pins a hex commit SHA (7..40 chars).
    public static func isImmutableGitHubCommitURL(_ source: String) -> Bool {
        guard let parsed = parseGitHubRepoFileRef(source) else { return false }
        let ref = parsed.firstRef
        guard (7...40).contains(ref.count) else { return false }
        return ref.unicodeScalars.allSatisfy {
            ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0)
        }
    }

    /// Extracts the repository-relative path tail from a GitHub repo file URL for deduplication/matching.
    public static func gitHubRepoFileRelPath(_ source: String) -> String? {
        parseGitHubRepoFileRef(source)?.relPath
    }

    private static func parseGitHubRepoFileRef(_ source: String) -> (firstRef: String, relPath: String)? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host?.lowercased() else {
            return nil
        }
        let parts = url.path.split(separator: "/").map { String($0) }
        guard !parts.contains("..") else { return nil }
        let rest: ArraySlice<String>
        switch host {
        case "github.com", "www.github.com":
            guard parts.count >= 5, parts[2] == "blob" || parts[2] == "raw" else { return nil }
            rest = parts[3...]
        case "raw.githubusercontent.com":
            guard parts.count >= 4 else { return nil }
            var slice = parts[2...]
            if slice.count >= 4 {
                let first = slice[slice.startIndex]
                let second = slice[slice.index(after: slice.startIndex)]
                if first == "refs" && (second == "heads" || second == "tags") {
                    slice = slice.dropFirst(2)
                }
            }
            rest = slice
        default:
            return nil
        }
        guard rest.count >= 2, let firstRef = rest.first, !firstRef.hasPrefix("-") else { return nil }
        let rel = rest.dropFirst().joined(separator: "/")
        guard !rel.isEmpty else { return nil }
        return (firstRef, rel.removingPercentEncoding ?? rel)
    }

    /// Returns true if the source path or URL has a raster image file extension (excluding SVG).
    public static func isRasterImagePath(_ source: String) -> Bool {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let pathOnly: String
        if let url = URL(string: trimmed), url.scheme == "http" || url.scheme == "https" || url.scheme == "file" {
            pathOnly = url.path
        } else {
            pathOnly = trimmed.split(separator: "?", maxSplits: 1).first.map(String.init) ?? trimmed
        }
        let ext = (pathOnly as NSString).pathExtension.lowercased()
        return imageExtensions.contains(ext)
    }

    /// Builds a `/v1/code/files/raw` API path, optionally requesting a server-side preview width for images.
    public static func rawFileRequestPath(
        source: String,
        projectId: String,
        threadId: String?,
        previewMaxWidth: Int? = nil
    ) -> String {
        var comps = URLComponents()
        comps.path = "/v1/code/files/raw"
        var items = [
            URLQueryItem(name: "projectId", value: projectId),
            URLQueryItem(name: "path", value: source),
        ]
        if let threadId, !threadId.isEmpty {
            items.append(URLQueryItem(name: "threadId", value: threadId))
        }
        if let previewMaxWidth, previewMaxWidth > 0 {
            items.append(URLQueryItem(name: "w", value: String(previewMaxWidth)))
        }
        comps.queryItems = items
        return comps.string ?? source
    }

    /// Rewrites an artifact content URL to request full original bytes (`full=1`), or strips preview sizing
    /// parameters from `/v1/code/files/raw`.
    public static func originalMediaSource(for source: String) -> String {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var comps = URLComponents(string: trimmed) else { return trimmed }
        let pathParts = comps.path.split(separator: "/").map(String.init)
        if pathParts.count >= 5,
           pathParts.suffix(5).prefix(3).elementsEqual(["v1", "code", "artifacts"]),
           pathParts.last == "content" {
            var items = (comps.queryItems ?? []).filter { $0.name != "w" && $0.name != "preview" && $0.name != "full" }
            items.append(URLQueryItem(name: "full", value: "1"))
            comps.queryItems = items
            return comps.string ?? trimmed
        }
        if comps.path.hasSuffix("/v1/code/files/raw") {
            let filtered = (comps.queryItems ?? []).filter { $0.name != "w" && $0.name != "preview" }
            comps.queryItems = filtered.isEmpty ? nil : filtered
            return comps.string ?? trimmed
        }
        return trimmed
    }

    /// Appends preview sizing query parameter (`w=<maxWidth>`) when the API path points to `/v1/code/files/raw`
    /// for a raster image and preview sizing is not already set.
    public static func previewAPIPath(for apiPath: String, maxWidth: Int = 1600) -> String {
        let trimmed = apiPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard maxWidth > 0, var comps = URLComponents(string: trimmed) else { return trimmed }
        guard comps.path.hasSuffix("/v1/code/files/raw") else { return trimmed }
        let items = comps.queryItems ?? []
        if items.contains(where: { $0.name == "w" || $0.name == "preview" || $0.name == "full" }) {
            return trimmed
        }
        if let targetPath = items.first(where: { $0.name == "path" })?.value,
           isRasterImagePath(targetPath) {
            comps.queryItems = items + [URLQueryItem(name: "w", value: String(maxWidth))]
            return comps.string ?? trimmed
        }
        return trimmed
    }

    public static func freshRequest(_ request: URLRequest) -> URLRequest {
        var request = request
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        return request
    }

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
        "doc", "docx", "docm", "dot", "dotx", "dotm",
        "xls", "xlsx", "xlsm", "xlsb", "xlt", "xltx", "xltm",
        "ppt", "pptx", "pptm", "pps", "ppsx", "pot", "potx",
        "pages", "numbers", "key", "rtf", "rtfd",
        "odt", "ods", "odp", "epub",
        // Korean word processor (shown when a Quick Look extension such as Hancom's is installed)
        "hwp", "hwpx",
        // Mail
        "eml",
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
            return pathVariants(trimmed).map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        }

        let cleanRel = trimmed.hasPrefix("./") ? String(trimmed.dropFirst(2)) : trimmed
        guard !cleanRel.isEmpty else { return [] }

        var candidates: [String] = []
        for relative in pathVariants(cleanRel) {
            for base in [worktreePath, workspacePath] {
                guard let base, !base.isEmpty else { continue }
                let resolved = URL(fileURLWithPath: base).appendingPathComponent(relative).standardizedFileURL.path
                if !candidates.contains(resolved) {
                    candidates.append(resolved)
                }
            }
        }
        return candidates
    }

    /// The first existing local filesystem item among `paths`, with whether it is a folder. With
    /// `matchingDirectory`, only folders (`true`) or only regular files (`false`) are returned.
    public static func existingLocalPath(
        among paths: [String],
        matchingDirectory expectedDirectory: Bool? = nil
    ) -> (path: String, isDirectory: Bool)? {
        for path in paths {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
               expectedDirectory.map({ isDirectory.boolValue == $0 }) ?? true {
                return (path, isDirectory.boolValue)
            }
        }
        return nil
    }

    /// The first existing local item a source names, as a file or a folder, or nil when nothing is on this Mac.
    public static func existingLocalPath(
        source: String,
        worktreePath: String?,
        workspacePath: String?,
        homeDirectory: String = NSHomeDirectory()
    ) -> (path: String, isDirectory: Bool)? {
        existingLocalPath(
            among: localCandidatePaths(
                source: source,
                worktreePath: worktreePath,
                workspacePath: workspacePath,
                homeDirectory: homeDirectory
            )
        )
    }

    /// Decodes a workspace path from a Markdown link or URL. Links that mix percent escapes with raw
    /// non-ASCII text (`%5B...%20LG전자%20....pdf`) are re-encoded by Foundation's URL parser, so one
    /// decode pass returns the mixed href with `%5B` / `%20` still inside; decode again once non-ASCII
    /// text came back.
    public static func decodedLinkPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let once = trimmed.removingPercentEncoding, once != trimmed else { return trimmed }
        guard once.contains(where: { !$0.isASCII }),
              let twice = once.removingPercentEncoding,
              twice != once else {
            return once
        }
        return twice
    }

    /// The path as given, plus its percent-decoded form when it still carries escapes from an older tab
    /// or link. Resolution checks both so a file whose name literally contains `%20` still opens.
    private static func pathVariants(_ path: String) -> [String] {
        guard path.contains("%"),
              let decoded = path.removingPercentEncoding,
              decoded != path else {
            return [path]
        }
        return [path, decoded]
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
