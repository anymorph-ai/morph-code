import Foundation

/// Pure state and boundary math for navigating an ordered gallery of enlarged images in a lightbox.
public struct MorphLightboxGalleryState: Equatable, Sendable {
    public let count: Int
    public let currentIndex: Int

    public init(count: Int, currentIndex: Int) {
        let safeCount = max(0, count)
        self.count = safeCount
        if safeCount == 0 {
            self.currentIndex = 0
        } else {
            self.currentIndex = min(max(0, currentIndex), safeCount - 1)
        }
    }

    public var hasMultiple: Bool { count > 1 }
    public var canGoPrevious: Bool { hasMultiple && currentIndex > 0 }
    public var canGoNext: Bool { hasMultiple && currentIndex < count - 1 }

    public var counterText: String? {
        guard hasMultiple else { return nil }
        return "\(currentIndex + 1) / \(count)"
    }

    public func stepped(by delta: Int) -> MorphLightboxGalleryState {
        guard hasMultiple, delta != 0 else { return self }
        return MorphLightboxGalleryState(count: count, currentIndex: currentIndex + delta)
    }

    /// Adjacent slide indices to prefetch (prioritizing forward movement, then backward).
    public func prefetchIndices(radius: Int = 1) -> [Int] {
        guard hasMultiple, radius > 0 else { return [] }
        var indices: [Int] = []
        indices.reserveCapacity(radius * 2)
        for offset in 1...radius {
            let next = currentIndex + offset
            if next < count {
                indices.append(next)
            }
            let prev = currentIndex - offset
            if prev >= 0 {
                indices.append(prev)
            }
        }
        return indices
    }
}

/// Collects every image rendered across a Morph Code thread/session (stored messages + active live run)
/// in visual top-to-bottom order, matching the deduplication and source resolution of `MorphCodeWorkspaceView`.
public enum CodeThreadImageGallery {
    public struct Entry: Identifiable, Equatable, Sendable {
        public enum Payload: Equatable, Sendable {
            case source(previewSource: String, originalSource: String)
            case attachment(id: String, base64: String)
        }

        public enum Origin: Equatable, Sendable {
            case userAttachment(messageId: String?, attachmentId: String)
            case userBlock(messageId: String, blockId: String)
            case midTurnUserBlock(messageId: String, blockId: String)
            case noteMarkdown(messageId: String, blockId: String?, source: String)
            case answerMarkdown(messageId: String, source: String)
            case cardBlock(messageId: String, blockId: String)
            case livePendingAttachment(attachmentId: String)
            case liveMidTurnUserBlock(blockId: String)
            case liveNoteMarkdown(blockId: String?, source: String)
            case liveImageBlock(blockId: String)
        }

        public let id: String
        public let title: String
        public let payload: Payload
        public let origin: Origin

        public init(id: String, title: String, payload: Payload, origin: Origin) {
            self.id = id
            self.title = title
            self.payload = payload
            self.origin = origin
        }

        var messageId: String? {
            switch origin {
            case .userAttachment(let messageId, _): return messageId
            case .userBlock(let messageId, _): return messageId
            case .midTurnUserBlock(let messageId, _): return messageId
            case .noteMarkdown(let messageId, _, _): return messageId
            case .answerMarkdown(let messageId, _): return messageId
            case .cardBlock(let messageId, _): return messageId
            case .livePendingAttachment, .liveMidTurnUserBlock, .liveNoteMarkdown, .liveImageBlock:
                return nil
            }
        }

        var isLive: Bool {
            switch origin {
            case .livePendingAttachment, .liveMidTurnUserBlock, .liveNoteMarkdown, .liveImageBlock:
                return true
            default:
                return false
            }
        }

        var attachmentId: String? {
            switch origin {
            case .userAttachment(_, let attachmentId), .livePendingAttachment(let attachmentId):
                return attachmentId
            default:
                return nil
            }
        }

        var blockId: String? {
            switch origin {
            case .userBlock(_, let blockId),
                 .midTurnUserBlock(_, let blockId),
                 .cardBlock(_, let blockId),
                 .liveMidTurnUserBlock(let blockId),
                 .liveImageBlock(let blockId):
                return blockId
            case .noteMarkdown(_, let blockId, _), .liveNoteMarkdown(let blockId, _):
                return blockId
            default:
                return nil
            }
        }

        var sourceKey: String? {
            switch payload {
            case .source(let preview, _): return preview
            case .attachment: return nil
            }
        }
    }

    public struct Target: Equatable, Sendable {
        public let messageId: String?
        public let blockId: String?
        public let attachmentId: String?
        public let source: String?
        public let title: String
        public let isLive: Bool

        public init(
            messageId: String? = nil,
            blockId: String? = nil,
            attachmentId: String? = nil,
            source: String? = nil,
            title: String,
            isLive: Bool = false
        ) {
            self.messageId = messageId
            self.blockId = blockId
            self.attachmentId = attachmentId
            self.source = source
            self.title = title
            self.isLive = isLive
        }
    }

    public static func displayTitle(forSource source: String, explicit: String? = nil) -> String {
        if let explicit {
            let trimmed = explicit.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        guard !source.hasPrefix("data:") else { return "Image" }
        let withoutQuery = source.split(separator: "?").first.map(String.init) ?? source
        let name = (withoutQuery as NSString).lastPathComponent
        return name.isEmpty ? "Image" : name
    }

    public static func collect(
        messages: [CodeMessage],
        livePendingImages: [CodeImageAttachment] = [],
        liveLayout: CodeLiveTurnLayout? = nil
    ) -> [Entry] {
        var entries: [Entry] = []

        for msg in messages {
            if msg.role == "user" {
                let userImages = (msg.blocks ?? []).filter { $0.kind == "image" || $0.artifactKind == "image" }
                for blk in userImages {
                    guard let src = nonEmpty(blk.imageUrl) ?? nonEmpty(blk.filePath) else { continue }
                    let title = displayTitle(forSource: src, explicit: blk.title)
                    entries.append(Entry(
                        id: "msg:\(msg.id):userBlock:\(blk.id)",
                        title: title,
                        payload: .source(previewSource: src, originalSource: src),
                        origin: .userBlock(messageId: msg.id, blockId: blk.id)
                    ))
                }
            } else if msg.role != "system" {
                let blocks = msg.blocks ?? []
                let hasMidTurnControls = blocks.contains { $0.kind == "user_input" || $0.kind == "model_switch" }

                // 1. Mid-turn user inputs (rendered at top of assistant turn).
                if hasMidTurnControls {
                    for block in blocks where block.kind == "user_input" && block.isUserInputShown {
                        for imgBlk in block.images ?? [] {
                            guard let src = nonEmpty(imgBlk.imageUrl) ?? nonEmpty(imgBlk.filePath) else { continue }
                            let title = displayTitle(forSource: src, explicit: imgBlk.title)
                            entries.append(Entry(
                                id: "msg:\(msg.id):midTurn:\(block.id):\(imgBlk.id)",
                                title: title,
                                payload: .source(previewSource: src, originalSource: src),
                                origin: .midTurnUserBlock(messageId: msg.id, blockId: imgBlk.id)
                            ))
                        }
                    }
                }

                // 2. Work-log note markdown images (deduplicated against final answer by `CodeTurnSummary.workItems`).
                let workLogBlocks: [CodeTurnBlock]
                if hasMidTurnControls {
                    let firstWorkIndex = blocks.firstIndex(where: {
                        $0.isStep || ($0.kind == "text" && !($0.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    })
                    workLogBlocks = blocks.enumerated().compactMap { index, block -> CodeTurnBlock? in
                        if block.kind == "user_input" { return nil }
                        if block.kind == "model_switch" {
                            guard let firstWorkIndex, index > firstWorkIndex else { return nil }
                        }
                        return block
                    }
                } else {
                    workLogBlocks = blocks
                }
                let workItems = CodeTurnSummary.workItems(workLogBlocks, answer: msg.content)
                for item in workItems {
                    guard case .note(let noteBlock) = item,
                          let noteText = noteBlock.content,
                          MorphMarkdownDocument.containsImageMarker(noteText) else { continue }
                    let rendered = MorphMarkdownDocument.renderedImages(in: noteText, preserveLineBreaks: false)
                    for (idx, img) in rendered.enumerated() {
                        let src = img.source.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !src.isEmpty else { continue }
                        let title = displayTitle(forSource: src, explicit: img.alt)
                        entries.append(Entry(
                            id: "msg:\(msg.id):note:\(noteBlock.id):\(idx)",
                            title: title,
                            payload: .source(previewSource: src, originalSource: src),
                            origin: .noteMarkdown(messageId: msg.id, blockId: noteBlock.id, source: src)
                        ))
                    }
                }

                // 3. Answer Markdown inline images (resolved through artifact hints).
                if MorphMarkdownDocument.containsImageMarker(msg.content) {
                    let hints = CodeTurnImageSupport.markdownImageHints(for: msg.content, blocks: blocks)
                    let rendered = MorphMarkdownDocument.renderedImages(in: msg.content, preserveLineBreaks: false)
                    for (idx, img) in rendered.enumerated() {
                        let resolved = nonEmpty(hints[img.source]?.preferredSource) ?? img.source.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !resolved.isEmpty else { continue }
                        let title = displayTitle(forSource: resolved, explicit: img.alt)
                        entries.append(Entry(
                            id: "msg:\(msg.id):md:\(idx)",
                            title: title,
                            payload: .source(previewSource: resolved, originalSource: resolved),
                            origin: .answerMarkdown(messageId: msg.id, source: resolved)
                        ))
                    }
                }

                // 4. Artifact / image card blocks not already embedded in Markdown.
                var preExtractedTargets: Set<String>? = nil
                for blk in blocks where blk.kind == "artifact" || blk.kind == "image" {
                    guard CodeTurnImageSupport.isImageBlock(blk) else { continue }
                    let targets: Set<String>
                    if let existing = preExtractedTargets {
                        targets = existing
                    } else {
                        let extracted = Set(CodeTurnImageSupport.extractMarkdownImageTargets(from: msg.content))
                        preExtractedTargets = extracted
                        targets = extracted
                    }
                    if CodeTurnImageSupport.isImageBlockEmbedded(
                        in: targets,
                        filePath: blk.filePath,
                        imageUrl: blk.imageUrl ?? blk.artifactId.map { "/v1/code/artifacts/\($0)/content" },
                        sourceUrl: blk.sourceUrl
                    ) {
                        continue
                    }
                    guard let src = CodeTurnImageSupport.imageSource(for: blk) else { continue }
                    let title = displayTitle(forSource: src, explicit: blk.title)
                    entries.append(Entry(
                        id: "msg:\(msg.id):card:\(blk.id)",
                        title: title,
                        payload: .source(previewSource: src, originalSource: src),
                        origin: .cardBlock(messageId: msg.id, blockId: blk.id)
                    ))
                }
            }
        }

        // 5. Active live turn: pending user prompt images, live work feed notes/inputs, and live image blocks.
        for att in livePendingImages {
            guard let b64 = nonEmpty(att.dataBase64) else { continue }
            entries.append(Entry(
                id: "live:pending:\(att.id)",
                title: att.name,
                payload: .attachment(id: att.id, base64: b64),
                origin: .livePendingAttachment(attachmentId: att.id)
            ))
        }

        if let liveLayout {
            for item in liveLayout.feedItems {
                switch item {
                case .userInput(let block):
                    for imgBlk in block.images ?? [] {
                        guard let src = nonEmpty(imgBlk.imageUrl) ?? nonEmpty(imgBlk.filePath) else { continue }
                        let title = displayTitle(forSource: src, explicit: imgBlk.title)
                        entries.append(Entry(
                            id: "live:midTurn:\(block.id):\(imgBlk.id)",
                            title: title,
                            payload: .source(previewSource: src, originalSource: src),
                            origin: .liveMidTurnUserBlock(blockId: imgBlk.id)
                        ))
                    }
                case .note(let noteBlock):
                    guard let noteText = noteBlock.content,
                          MorphMarkdownDocument.containsImageMarker(noteText) else { continue }
                    let rendered = MorphMarkdownDocument.renderedImages(in: noteText, preserveLineBreaks: false)
                    for (idx, img) in rendered.enumerated() {
                        let src = img.source.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !src.isEmpty else { continue }
                        let title = displayTitle(forSource: src, explicit: img.alt)
                        entries.append(Entry(
                            id: "live:note:\(noteBlock.id):\(idx)",
                            title: title,
                            payload: .source(previewSource: src, originalSource: src),
                            origin: .liveNoteMarkdown(blockId: noteBlock.id, source: src)
                        ))
                    }
                case .thinking, .steps, .modelSwitch, .approval, .question, .compaction:
                    break
                }
            }

            for imgBlk in liveLayout.liveImages {
                guard let src = CodeTurnImageSupport.imageSource(for: imgBlk) else { continue }
                let title = displayTitle(forSource: src, explicit: imgBlk.title)
                entries.append(Entry(
                    id: "live:img:\(imgBlk.id)",
                    title: title,
                    payload: .source(previewSource: src, originalSource: src),
                    origin: .liveImageBlock(blockId: imgBlk.id)
                ))
            }
        }

        return entries
    }

    public static func resolveIndex(in entries: [Entry], matching target: Target) -> Int? {
        if let attachmentId = target.attachmentId {
            if let idx = entries.firstIndex(where: { $0.attachmentId == attachmentId }) {
                return idx
            }
        }

        if let blockId = target.blockId {
            if let messageId = target.messageId {
                if let idx = entries.firstIndex(where: { $0.messageId == messageId && $0.blockId == blockId }) {
                    return idx
                }
            } else if target.isLive {
                if let idx = entries.firstIndex(where: { $0.isLive && $0.blockId == blockId }) {
                    return idx
                }
            }
            if let idx = entries.firstIndex(where: { $0.blockId == blockId }) {
                return idx
            }
        }

        if let source = nonEmpty(target.source) {
            if let messageId = target.messageId {
                if let idx = entries.firstIndex(where: { $0.messageId == messageId && $0.sourceKey == source && $0.title == target.title }) {
                    return idx
                }
                if let idx = entries.firstIndex(where: { $0.messageId == messageId && $0.sourceKey == source }) {
                    return idx
                }
            } else if target.isLive {
                if let idx = entries.firstIndex(where: { $0.isLive && $0.sourceKey == source && $0.title == target.title }) {
                    return idx
                }
                if let idx = entries.firstIndex(where: { $0.isLive && $0.sourceKey == source }) {
                    return idx
                }
            }
            if let idx = entries.firstIndex(where: { $0.sourceKey == source && $0.title == target.title }) {
                return idx
            }
            if let idx = entries.firstIndex(where: { $0.sourceKey == source }) {
                return idx
            }
        }

        if let messageId = target.messageId {
            if let idx = entries.firstIndex(where: { $0.messageId == messageId && $0.title == target.title }) {
                return idx
            }
        } else if target.isLive {
            if let idx = entries.firstIndex(where: { $0.isLive && $0.title == target.title }) {
                return idx
            }
        }

        return nil
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
