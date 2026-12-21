import Foundation

/// Limits mirrored from `morphcode/internal/model/question_attachments.go`.
public enum CodeQuestionAttachmentLimits {
    public static let maxCount = 6
    public static let maxBytesPerFile = 5 * 1024 * 1024
    public static let maxTotalBytes = 12 * 1024 * 1024
}

public enum CodeQuestionAttachmentError: LocalizedError, Equatable, Sendable {
    case tooManyAttachments
    case emptyFile(name: String)
    case fileTooLarge(name: String, maxBytes: Int)
    case totalSizeTooLarge(maxBytes: Int)
    case invalidFileName

    public var errorDescription: String? {
        switch self {
        case .tooManyAttachments:
            return "You can attach up to \(CodeQuestionAttachmentLimits.maxCount) files."
        case .emptyFile(let name):
            return "\(name) is empty."
        case .fileTooLarge(let name, let maxBytes):
            return "\(name) exceeds the \(CodeQuestionAttachment.formatBytes(Int64(maxBytes))) per-file limit."
        case .totalSizeTooLarge(let maxBytes):
            return "Attachments exceed the \(CodeQuestionAttachment.formatBytes(Int64(maxBytes))) total limit."
        case .invalidFileName:
            return "The file name is invalid."
        }
    }
}

/// A file attached to a Code question answer.
///
/// Wire shape (Go contract): `{ name, mimeType, dataBase64?, sizeBytes? }`.
/// `id` is local-only and never encoded; decoded summaries get a fresh UUID.
public struct CodeQuestionAttachment: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var mimeType: String
    public var dataBase64: String?
    public var sizeBytes: Int64?

    public init(
        id: String = UUID().uuidString,
        name: String,
        mimeType: String,
        dataBase64: String? = nil,
        sizeBytes: Int64? = nil
    ) {
        self.id = id
        self.name = name
        self.mimeType = mimeType
        self.dataBase64 = dataBase64
        self.sizeBytes = sizeBytes
    }

    private enum CodingKeys: String, CodingKey {
        case name, mimeType, dataBase64, sizeBytes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = UUID().uuidString
        self.name = try container.decode(String.self, forKey: .name)
        self.mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType) ?? "application/octet-stream"
        self.dataBase64 = try container.decodeIfPresent(String.self, forKey: .dataBase64)
        self.sizeBytes = try container.decodeIfPresent(Int64.self, forKey: .sizeBytes)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(mimeType, forKey: .mimeType)
        try container.encodeIfPresent(dataBase64, forKey: .dataBase64)
        try container.encodeIfPresent(sizeBytes, forKey: .sizeBytes)
    }

    /// Equality ignores the local-only `id` so re-decoded summaries compare equal.
    public static func == (lhs: CodeQuestionAttachment, rhs: CodeQuestionAttachment) -> Bool {
        lhs.name == rhs.name
            && lhs.mimeType == rhs.mimeType
            && lhs.dataBase64 == rhs.dataBase64
            && lhs.sizeBytes == rhs.sizeBytes
    }

    public var isImage: Bool { mimeType.lowercased().hasPrefix("image/") }

    /// Decoded byte size: `sizeBytes` if known, else derived from `dataBase64`.
    public var resolvedSizeBytes: Int64 {
        if let sizeBytes { return sizeBytes }
        guard let dataBase64, let data = Data(base64Encoded: dataBase64) else { return 0 }
        return Int64(data.count)
    }

    public var formattedSize: String { Self.formatBytes(resolvedSizeBytes) }

    /// Deterministic B / KB / MB formatting (1024-based).
    public static func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        return String(format: "%.1f MB", kb / 1024)
    }

    /// Builds a validated attachment, enforcing the Go-side count / per-file / total caps.
    public static func make(
        fileName: String,
        mimeType: String,
        data: Data,
        existing: [CodeQuestionAttachment] = []
    ) throws -> CodeQuestionAttachment {
        let name = try sanitizeFileName(fileName)
        if existing.count >= CodeQuestionAttachmentLimits.maxCount {
            throw CodeQuestionAttachmentError.tooManyAttachments
        }
        if data.isEmpty {
            throw CodeQuestionAttachmentError.emptyFile(name: name)
        }
        if data.count > CodeQuestionAttachmentLimits.maxBytesPerFile {
            throw CodeQuestionAttachmentError.fileTooLarge(name: name, maxBytes: CodeQuestionAttachmentLimits.maxBytesPerFile)
        }
        let existingTotal = existing.reduce(Int64(0)) { $0 + $1.resolvedSizeBytes }
        if existingTotal + Int64(data.count) > Int64(CodeQuestionAttachmentLimits.maxTotalBytes) {
            throw CodeQuestionAttachmentError.totalSizeTooLarge(maxBytes: CodeQuestionAttachmentLimits.maxTotalBytes)
        }
        let trimmedMime = mimeType.trimmingCharacters(in: .whitespacesAndNewlines)
        return CodeQuestionAttachment(
            name: name,
            mimeType: trimmedMime.isEmpty ? "application/octet-stream" : trimmedMime,
            dataBase64: data.base64EncodedString(),
            sizeBytes: Int64(data.count)
        )
    }

    /// Keeps only the last path component and rejects empty, `.`, `..`, or control characters.
    static func sanitizeFileName(_ raw: String) throws -> String {
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        let base = normalized.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
        let name = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name == "." || name == ".." {
            throw CodeQuestionAttachmentError.invalidFileName
        }
        if name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            throw CodeQuestionAttachmentError.invalidFileName
        }
        return name
    }
}
