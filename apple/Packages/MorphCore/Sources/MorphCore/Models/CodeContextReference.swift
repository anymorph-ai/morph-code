import Foundation

/// What a composer mention points at: `@thread`, `#PR`, `@project` or `@model`.
public enum CodeContextReferenceKind: String, Codable, Sendable, CaseIterable {
    case thread
    case pr
    case project
    case model
}

/// A thread, pull request, project or model the member mentioned in the composer, sent with a request.
///
/// The daemon (`model.ContextReference`) keeps threads and projects only when they are the member's own, reads their
/// title, branch and path back from its store, and hands the agent a short `[Referenced context]` block before the
/// request. The stored message keeps the references so they show as chips above the member's words.
public struct CodeContextReference: Codable, Sendable, Identifiable, Equatable, Hashable {
    /// `thread`, `pr`, `project` or `model`; see `kindValue`.
    public let kind: String
    /// The thread, project or model id, or the pull request number as text.
    public let id: String
    public let label: String
    public let title: String?
    public let url: String?
    /// The pull request number (`kind == "pr"`).
    public let number: Int?
    public let branch: String?
    public let workspacePath: String?
    public let modelId: String?

    /// The capability a daemon lists when it takes `references` on a request.
    public static let daemonCapability = "references"

    /// The most references one request carries, as the daemon keeps them.
    public static let maxCount = 12
    /// The longest label or title in characters, as the daemon cuts them.
    public static let maxCharacters = 200

    public init(
        kind: String,
        id: String,
        label: String,
        title: String? = nil,
        url: String? = nil,
        number: Int? = nil,
        branch: String? = nil,
        workspacePath: String? = nil,
        modelId: String? = nil
    ) {
        self.kind = kind
        self.id = id
        self.label = label
        self.title = title
        self.url = url
        self.number = number
        self.branch = branch
        self.workspacePath = workspacePath
        self.modelId = modelId
    }

    public init(
        kind: CodeContextReferenceKind,
        id: String,
        label: String,
        title: String? = nil,
        url: String? = nil,
        number: Int? = nil,
        branch: String? = nil,
        workspacePath: String? = nil,
        modelId: String? = nil
    ) {
        self.init(
            kind: kind.rawValue,
            id: id,
            label: label,
            title: title,
            url: url,
            number: number,
            branch: branch,
            workspacePath: workspacePath,
            modelId: modelId
        )
    }

    /// A pull request from the project's list, as a `#PR` mention.
    public init(pullRequest pr: CodeGitPRSummary) {
        self.init(
            kind: .pr,
            id: String(pr.number),
            label: pr.title,
            title: pr.title,
            url: pr.url,
            number: pr.number,
            branch: pr.headRefName
        )
    }

    public var kindValue: CodeContextReferenceKind? {
        CodeContextReferenceKind(rawValue: kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// The kind and id together, unique among a request's references.
    public var key: String { "\(kind):\(id)" }

    /// The name the reference reads as: its title, label, model id or id, whichever is set first.
    public var displayName: String {
        let candidates: [String?]
        switch kindValue {
        case .project: candidates = [label, title, id]
        case .model: candidates = [label, title, modelId, id]
        default: candidates = [title, label, id]
        }
        return candidates.lazy.compactMap { $0.map(Self.oneLine) }.first { !$0.isEmpty } ?? id
    }

    /// The mention as its chip shows it: `#123 title` for a pull request, `@name` for the rest.
    public var chipLabel: String {
        switch kindValue {
        case .pr:
            let number = number.map(String.init) ?? id
            let name = [title, label].lazy.compactMap { $0.map(Self.oneLine) }.first { !$0.isEmpty }
            return name.map { "#\(number) \($0)" } ?? "#\(number)"
        default:
            return "@" + displayName
        }
    }

    /// The SF Symbol the chip wears.
    public var systemImage: String {
        switch kindValue {
        case .thread: return "bubble.left"
        case .pr: return "arrow.triangle.pull"
        case .project: return "folder"
        case .model: return "cpu"
        case nil: return "at"
        }
    }

    /// The references a request sends, the way the daemon keeps them: strings trimmed, unknown kinds and references
    /// without an id dropped (a pull request takes its number as id), repeats of a kind and id dropped, at most
    /// `maxCount`, labels and titles cut to `maxCharacters`, and URLs other than http(s) cleared.
    public static func sanitized(_ refs: [CodeContextReference]) -> [CodeContextReference] {
        var kept: [CodeContextReference] = []
        var seen = Set<String>()
        for ref in refs {
            if kept.count >= maxCount { break }
            guard let kind = ref.kindValue else { continue }
            var id = ref.id.trimmingCharacters(in: .whitespacesAndNewlines)
            var number: Int?
            if kind == .pr {
                number = ref.number.flatMap { $0 > 0 ? $0 : nil }
                if id.isEmpty, let number { id = String(number) }
            }
            guard !id.isEmpty else { continue }
            var url = trimmedOrNil(ref.url)
            if let value = url, !(value.hasPrefix("http://") || value.hasPrefix("https://")) {
                url = nil
            }
            let clean = CodeContextReference(
                kind: kind,
                id: id,
                label: String(ref.label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxCharacters)),
                title: trimmedOrNil(ref.title).map { String($0.prefix(maxCharacters)) },
                url: url,
                number: number,
                branch: trimmedOrNil(ref.branch),
                workspacePath: trimmedOrNil(ref.workspacePath),
                modelId: trimmedOrNil(ref.modelId)
            )
            guard seen.insert(clean.key).inserted else { continue }
            kept.append(clean)
        }
        return kept
    }

    /// The request with a `[Referenced context]` block naming its references written in front, for a daemon that
    /// predates references and would otherwise drop them without a word.
    public static func inlined(_ refs: [CodeContextReference], into prompt: String) -> String {
        let refs = sanitized(refs)
        guard !refs.isEmpty else { return prompt }
        var lines = ["[Referenced context]"]
        for ref in refs {
            switch ref.kindValue {
            case .thread:
                var details = ["id: \(ref.id)"]
                if let branch = ref.branch { details.append("branch: \(oneLine(branch))") }
                lines.append("- Thread: \"\(ref.displayName)\" (\(details.joined(separator: ", ")))")
            case .pr:
                var line = "- Pull Request #\(ref.number.map(String.init) ?? oneLine(ref.id))"
                if let name = [ref.title, ref.label].lazy.compactMap({ $0.map(oneLine) }).first(where: { !$0.isEmpty }) {
                    line += ": \"\(name)\""
                }
                var details: [String] = []
                if let url = ref.url { details.append(oneLine(url)) }
                if let branch = ref.branch { details.append("branch: \(oneLine(branch))") }
                if !details.isEmpty { line += " (\(details.joined(separator: ", ")))" }
                lines.append(line)
            case .project:
                var line = "- Project: \"\(ref.displayName)\""
                if let path = ref.workspacePath { line += " (path: \(oneLine(path)))" }
                lines.append(line)
            case .model:
                lines.append("- Referenced model: \(oneLine(ref.modelId ?? ref.id))")
            case nil:
                continue
            }
        }
        let block = lines.joined(separator: "\n")
        let request = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return request.isEmpty ? block : block + "\n\n" + request
    }

    /// The value on one line: every run of spaces and line breaks becomes one space.
    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func trimmedOrNil(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

/// One pull request of a project's list, as the composer's `#PR` picker shows it (`model.GitPRSummary`).
public struct CodeGitPRSummary: Codable, Sendable, Identifiable, Equatable, Hashable {
    public let number: Int
    public let title: String
    public let state: String
    public let url: String
    public let headRefName: String?
    public let baseRefName: String?
    public let author: String?
    public let updatedAt: String?
    public let isDraft: Bool?

    public var id: Int { number }

    public init(
        number: Int,
        title: String,
        state: String,
        url: String,
        headRefName: String? = nil,
        baseRefName: String? = nil,
        author: String? = nil,
        updatedAt: String? = nil,
        isDraft: Bool? = nil
    ) {
        self.number = number
        self.title = title
        self.state = state
        self.url = url
        self.headRefName = headRefName
        self.baseRefName = baseRefName
        self.author = author
        self.updatedAt = updatedAt
        self.isDraft = isDraft
    }
}

/// `GET /v1/code/projects/{id}/git/prs`: the project's pull requests, the thread's own first. `available` is false
/// when the daemon cannot list them (no `gh`, or a Morph relay origin).
public struct CodeGitPRListResponse: Codable, Sendable, Equatable {
    public let available: Bool
    public let prs: [CodeGitPRSummary]

    public init(available: Bool, prs: [CodeGitPRSummary] = []) {
        self.available = available
        self.prs = prs
    }

    private enum CodingKeys: String, CodingKey {
        case available, prs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        available = try container.decodeIfPresent(Bool.self, forKey: .available) ?? false
        prs = try container.decodeIfPresent([CodeGitPRSummary].self, forKey: .prs) ?? []
    }
}

public extension CodeMessage {
    /// The threads, pull requests, projects and models the member referenced with this message.
    var contextReferences: [CodeContextReference] {
        references ?? []
    }
}
