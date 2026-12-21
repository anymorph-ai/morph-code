import Foundation

/// Pure helpers for deduplicating Markdown-embedded images against turn artifact blocks
/// and parsing inline Markdown/HTML image targets cleanly across all AI engines.
public enum CodeTurnImageSupport {
    private static let markdownImageRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"!\[[^\]]*\]\((<[^>]+>|[^)\s]+)(?:\s+(?:"[^"]*"|'[^']*'))?\)"#
    )
    private static let htmlImgTagRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"<img\b[^>]*>"#,
        options: [.caseInsensitive]
    )
    private static let htmlImgSrcRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\bsrc\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s>]+))"#,
        options: [.caseInsensitive]
    )

    /// Extracts raw image targets from Markdown image syntax (`![alt](target)`) and HTML `<img src="...">` tags.
    /// Deliberately ignores plain Markdown links (`[label](target)`) and parenthetical mentions (`(file.png)`).
    public static func extractMarkdownImageTargets(from markdown: String) -> [String] {
        // Fast zero-allocation UTF-8 pre-check skips NSString bridging and regex scans on text-only messages.
        guard MorphMarkdownDocument.containsImageMarker(markdown) else {
            return []
        }
        var out: [String] = []
        for chunk in MorphMarkdownDocument.markdownProseChunks(markdown) {
            guard MorphMarkdownDocument.containsImageMarker(chunk) else { continue }
            let ns = chunk as NSString
            let codeMask = MorphMarkdownDocument.inlineCodeMaskUTF16(in: chunk)

            if chunk.contains("!["), let regex = markdownImageRegex {
                let matches = regex.matches(in: chunk, range: NSRange(location: 0, length: ns.length))
                out.reserveCapacity(out.count + matches.count)
                for match in matches {
                    guard !codeMask.ignores(match.range), match.numberOfRanges >= 2 else { continue }
                    var raw = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if raw.hasPrefix("<"), raw.hasSuffix(">"), raw.count >= 2 {
                        raw = String(raw.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if !raw.isEmpty {
                        out.append(raw)
                    }
                }
            }

            if chunk.localizedCaseInsensitiveContains("<img"),
               let tagRegex = htmlImgTagRegex,
               let srcRegex = htmlImgSrcRegex {
                let tags = tagRegex.matches(in: chunk, range: NSRange(location: 0, length: ns.length))
                for tagMatch in tags {
                    guard !codeMask.ignores(tagMatch.range) else { continue }
                    let tag = ns.substring(with: tagMatch.range)
                    let tagNS = tag as NSString
                    guard let srcMatch = srcRegex.firstMatch(in: tag, range: NSRange(location: 0, length: tagNS.length)) else {
                        continue
                    }
                    var raw = ""
                    for idx in 1..<srcMatch.numberOfRanges {
                        let r = srcMatch.range(at: idx)
                        if r.location != NSNotFound {
                            raw = tagNS.substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines)
                            break
                        }
                    }
                    if !raw.isEmpty {
                        out.append(raw)
                    }
                }
            }
        }

        return out
    }

    public enum CardBlockGroup: Identifiable, Equatable, Sendable {
        case images([CodeTurnBlock])
        case block(CodeTurnBlock)

        public var id: String {
            switch self {
            case .images(let blocks):
                return "images-\(blocks.map(\.id).joined(separator: "-"))"
            case .block(let block):
                return block.id
            }
        }
    }

    /// Returns true when the turn block represents an image artifact or image block.
    public static func isImageBlock(_ block: CodeTurnBlock) -> Bool {
        block.kind == "image"
            || block.artifactKind == "image"
            || (block.mimeType?.lowercased().hasPrefix("image/") ?? false)
    }

    /// Resolves the loadable image source for a renderable image block, or nil when not an image or no source exists.
    public static func imageSource(for block: CodeTurnBlock) -> String? {
        guard isImageBlock(block) else { return nil }
        let candidates: [String?] = [
            block.imageUrl,
            block.artifactId.map { "/v1/code/artifacts/\($0)/content" },
            block.filePath,
        ]
        for candidate in candidates {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    /// Groups consecutive renderable image artifact blocks so they can be laid out side-by-side in a flow layout
    /// while preserving order relative to non-image cards.
    public static func groupCardBlocks(_ blocks: [CodeTurnBlock]) -> [CardBlockGroup] {
        var result: [CardBlockGroup] = []
        var pendingImages: [CodeTurnBlock] = []

        func flushImages() {
            guard !pendingImages.isEmpty else { return }
            result.append(.images(pendingImages))
            pendingImages.removeAll(keepingCapacity: true)
        }

        for block in blocks {
            if (block.kind == "artifact" || block.kind == "image"), imageSource(for: block) != nil {
                pendingImages.append(block)
            } else {
                flushImages()
                result.append(.block(block))
            }
        }
        flushImages()
        return result
    }

    /// Per-target hint resolved from a message's image artifact blocks so inline Markdown images
    /// can prefer the snapshotted/thumbnail artifact URL and reserve exact layout dimensions before bytes arrive.
    public struct MarkdownImageHint: Equatable, Sendable {
        public let preferredSource: String?
        public let pixelWidth: Int?
        public let pixelHeight: Int?

        public init(preferredSource: String? = nil, pixelWidth: Int? = nil, pixelHeight: Int? = nil) {
            self.preferredSource = preferredSource
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
        }
    }

    /// Maps each Markdown/HTML image target in `markdown` to its matching image artifact block's
    /// immutable URL and pixel dimensions (when available).
    public static func markdownImageHints(
        for markdown: String,
        blocks: [CodeTurnBlock]
    ) -> [String: MarkdownImageHint] {
        let targets = extractMarkdownImageTargets(from: markdown)
        guard !targets.isEmpty, !blocks.isEmpty else { return [:] }
        let imageBlocks = blocks.filter(isImageBlock)
        guard !imageBlocks.isEmpty else { return [:] }

        var hints: [String: MarkdownImageHint] = [:]
        hints.reserveCapacity(targets.count)
        for rawTarget in targets {
            if hints[rawTarget] != nil { continue }
            guard let matched = matchingImageBlock(forMarkdownTarget: rawTarget, in: imageBlocks) else { continue }
            let preferred = imageSource(for: matched)
            let w = (matched.imageWidth ?? 0) > 0 ? matched.imageWidth : nil
            let h = (matched.imageHeight ?? 0) > 0 ? matched.imageHeight : nil
            if preferred != nil || (w != nil && h != nil) {
                hints[rawTarget] = MarkdownImageHint(preferredSource: preferred, pixelWidth: w, pixelHeight: h)
            }
        }
        return hints
    }

    private static func matchingImageBlock(
        forMarkdownTarget rawTarget: String,
        in blocks: [CodeTurnBlock]
    ) -> CodeTurnBlock? {
        let trimmedTarget = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTarget.isEmpty else { return nil }
        let normTarget = normalizeLocalPath(trimmedTarget)
        let ghRelTarget = MorphFileViewerSupport.gitHubRepoFileRelPath(trimmedTarget)

        for block in blocks {
            if let srcUrl = block.sourceUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
               !srcUrl.isEmpty, srcUrl == trimmedTarget {
                return block
            }
            if let imgUrl = block.imageUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
               !imgUrl.isEmpty, imgUrl == trimmedTarget {
                return block
            }
            if let normFile = block.filePath.flatMap(normalizeLocalPath), !normFile.isEmpty {
                if let normTarget, !normTarget.isEmpty {
                    if normFile == normTarget
                        || (!normTarget.hasPrefix("/") && normFile.hasSuffix("/\(normTarget)"))
                        || (!normFile.hasPrefix("/") && normTarget.hasSuffix("/\(normFile)")) {
                        return block
                    }
                }
                if let ghRelTarget, !ghRelTarget.isEmpty {
                    if normFile == ghRelTarget || normFile.hasSuffix("/\(ghRelTarget)") {
                        return block
                    }
                }
            }
        }
        return nil
    }

    /// Checks whether an image block is already embedded using a pre-extracted target set so callers with K image
    /// blocks extract Markdown image targets once per message instead of K times.
    public static func isImageBlockEmbedded(
        in preExtractedTargets: Set<String>,
        filePath: String?,
        imageUrl: String?,
        sourceUrl: String? = nil
    ) -> Bool {
        guard !preExtractedTargets.isEmpty else { return false }

        let trimmedUrl = imageUrl?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSourceUrl = sourceUrl?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedSourceUrl, !trimmedSourceUrl.isEmpty, preExtractedTargets.contains(trimmedSourceUrl) {
            return true
        }
        if let trimmedUrl, !trimmedUrl.isEmpty, preExtractedTargets.contains(trimmedUrl) {
            return true
        }

        guard let normFile = filePath.flatMap(normalizeLocalPath), !normFile.isEmpty else {
            return false
        }
        if preExtractedTargets.contains(normFile) {
            return true
        }

        for rawTarget in preExtractedTargets {
            if let ghRel = MorphFileViewerSupport.gitHubRepoFileRelPath(rawTarget), !ghRel.isEmpty {
                if normFile == ghRel || normFile.hasSuffix("/\(ghRel)") {
                    return true
                }
            }
            guard let normTarget = normalizeLocalPath(rawTarget), !normTarget.isEmpty else { continue }

            if normFile == normTarget {
                return true
            }
            if !normTarget.hasPrefix("/"), normFile.hasSuffix("/\(normTarget)") {
                return true
            }
            if !normFile.hasPrefix("/"), normTarget.hasSuffix("/\(normFile)") {
                return true
            }
        }
        return false
    }

    /// Returns true when the given image block is already rendered inline by Markdown `![...](...)` or `<img src=...>`,
    /// handling absolute paths, workspace-relative paths, `./` prefixes, `file://` URLs,
    /// percent-encoded characters, GitHub repo file URLs, and artifact content URLs.
    public static func isImageBlockEmbeddedInMarkdown(
        filePath: String?,
        imageUrl: String?,
        sourceUrl: String? = nil,
        markdown: String
    ) -> Bool {
        let targets = extractMarkdownImageTargets(from: markdown)
        guard !targets.isEmpty else { return false }
        return isImageBlockEmbedded(
            in: Set(targets),
            filePath: filePath,
            imageUrl: imageUrl,
            sourceUrl: sourceUrl
        )
    }

    private static func normalizeLocalPath(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        let lower = s.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("data:") {
            return nil
        }
        if lower.hasPrefix("file://localhost/") {
            s = String(s.dropFirst("file://localhost".count))
        } else if lower.hasPrefix("file://") {
            s = String(s.dropFirst("file://".count))
        }
        if let q = s.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            s = String(s[..<q])
        }
        if let decoded = s.removingPercentEncoding {
            s = decoded
        }
        while s.hasPrefix("./") {
            s = String(s.dropFirst(2))
        }
        while s.contains("//") {
            s = s.replacingOccurrences(of: "//", with: "/")
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
