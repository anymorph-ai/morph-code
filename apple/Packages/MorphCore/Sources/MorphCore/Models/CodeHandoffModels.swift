import Foundation

/// One redacted message carried by a portable thread handoff (`HandoffMessage` in morphcode, ENG-7637).
public struct CodeHandoffMessage: Codable, Hashable, Sendable {
    public var role: String
    public var text: String
    public var createdAt: String?

    public init(role: String, text: String, createdAt: String? = nil) {
        self.role = role
        self.text = text
        self.createdAt = createdAt
    }
}

/// Redacted, portable summary of a Code thread (`PortableHandoff` in morphcode).
public struct CodePortableHandoff: Codable, Hashable, Sendable {
    public var version: Int
    public var sourceThreadId: String?
    public var sourceTitle: String
    public var sourceProjectId: String?
    public var sourceProjectName: String?
    public var sourceModel: String?
    public var sourceBranch: String?
    public var goalText: String?
    public var goalStatus: String?
    public var note: String?
    public var changedFiles: [String]?
    public var recentMessages: [CodeHandoffMessage]
    public var summaryMarkdown: String
    public var deepLinkUrl: String
    public var createdAt: String

    public init(
        version: Int = 1,
        sourceThreadId: String? = nil,
        sourceTitle: String,
        sourceProjectId: String? = nil,
        sourceProjectName: String? = nil,
        sourceModel: String? = nil,
        sourceBranch: String? = nil,
        goalText: String? = nil,
        goalStatus: String? = nil,
        note: String? = nil,
        changedFiles: [String]? = nil,
        recentMessages: [CodeHandoffMessage] = [],
        summaryMarkdown: String,
        deepLinkUrl: String,
        createdAt: String
    ) {
        self.version = version
        self.sourceThreadId = sourceThreadId
        self.sourceTitle = sourceTitle
        self.sourceProjectId = sourceProjectId
        self.sourceProjectName = sourceProjectName
        self.sourceModel = sourceModel
        self.sourceBranch = sourceBranch
        self.goalText = goalText
        self.goalStatus = goalStatus
        self.note = note
        self.changedFiles = changedFiles
        self.recentMessages = recentMessages
        self.summaryMarkdown = summaryMarkdown
        self.deepLinkUrl = deepLinkUrl
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        sourceThreadId = try c.decodeIfPresent(String.self, forKey: .sourceThreadId)
        sourceTitle = try c.decodeIfPresent(String.self, forKey: .sourceTitle) ?? ""
        sourceProjectId = try c.decodeIfPresent(String.self, forKey: .sourceProjectId)
        sourceProjectName = try c.decodeIfPresent(String.self, forKey: .sourceProjectName)
        sourceModel = try c.decodeIfPresent(String.self, forKey: .sourceModel)
        sourceBranch = try c.decodeIfPresent(String.self, forKey: .sourceBranch)
        goalText = try c.decodeIfPresent(String.self, forKey: .goalText)
        goalStatus = try c.decodeIfPresent(String.self, forKey: .goalStatus)
        note = try c.decodeIfPresent(String.self, forKey: .note)
        changedFiles = try c.decodeIfPresent([String].self, forKey: .changedFiles)
        recentMessages = try c.decodeIfPresent([CodeHandoffMessage].self, forKey: .recentMessages) ?? []
        summaryMarkdown = try c.decodeIfPresent(String.self, forKey: .summaryMarkdown) ?? ""
        deepLinkUrl = try c.decodeIfPresent(String.self, forKey: .deepLinkUrl) ?? ""
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
    }
}

/// `POST /v1/code/threads/{id}/handoff` response body.
public struct CodeThreadHandoffEnvelope: Codable, Hashable, Sendable {
    public var handoff: CodePortableHandoff

    public init(handoff: CodePortableHandoff) {
        self.handoff = handoff
    }
}

/// `POST /v1/code/threads/from-handoff` response body. The thread is created idle; `prefillPrompt` is only placed in
/// the composer for the member to review and send.
public struct CodeCreateFromHandoffResponse: Codable, Sendable {
    public var thread: CodeThread
    public var prefillPrompt: String

    public init(thread: CodeThread, prefillPrompt: String) {
        self.thread = thread
        self.prefillPrompt = prefillPrompt
    }
}

/// A `morph://new` or `morph://code/new` link that opens a prefilled, unsent new Code thread.
/// External links may only prefill: there is deliberately no auto-send or auto-start field, and any such query
/// parameter is ignored.
public struct MorphNewThreadDeepLink: Equatable, Sendable {
    public static let maxPromptLength = 4000
    public static let maxShortFieldLength = 256
    public static let maxPathLength = 1024
    public static let maxURLBytes = 2048

    public var project: String?
    public var path: String?
    public var title: String?
    public var model: String?
    public var effort: String?
    public var envMode: String?
    public var branch: String?
    public var prompt: String?

    public init(
        project: String? = nil,
        path: String? = nil,
        title: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        envMode: String? = nil,
        branch: String? = nil,
        prompt: String? = nil
    ) {
        self.project = project
        self.path = path
        self.title = title
        self.model = model
        self.effort = effort
        self.envMode = envMode
        self.branch = branch
        self.prompt = prompt
    }

    /// Parses `morph://new?...` and `morph://code/new?...` (scheme, host and path compared case-insensitively).
    public static func parse(_ url: URL) -> MorphNewThreadDeepLink? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "morph" else { return nil }
        let host = (components.host ?? "").lowercased()
        let path = components.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let matches = (host == "new" && path.isEmpty) || (host == "code" && path == "new")
        guard matches else { return nil }

        var values: [String: String] = [:]
        for item in components.queryItems ?? [] where values[item.name] == nil {
            if let value = item.value { values[item.name] = value }
        }
        func field(_ name: String, cap: Int) -> String? {
            guard let raw = values[name] else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return trimmed.count > cap ? String(trimmed.prefix(cap)) : trimmed
        }
        return MorphNewThreadDeepLink(
            project: field("project", cap: maxShortFieldLength),
            path: field("path", cap: maxPathLength),
            title: field("title", cap: maxShortFieldLength),
            model: field("model", cap: maxShortFieldLength),
            effort: field("effort", cap: maxShortFieldLength),
            envMode: field("envMode", cap: maxShortFieldLength),
            branch: field("branch", cap: maxShortFieldLength),
            prompt: field("prompt", cap: maxPromptLength)
        )
    }

    /// Builds `morph://code/new?...`, omitting empty fields and trimming `prompt` on Unicode scalar boundaries so the
    /// whole URL stays within `maxURLBytes` UTF-8 bytes.
    public func buildURL() -> URL? {
        func nonEmpty(_ value: String?) -> String? {
            guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
            return v
        }
        let base: [(String, String?)] = [
            ("project", nonEmpty(project)),
            ("path", nonEmpty(path)),
            ("title", nonEmpty(title)),
            ("model", nonEmpty(model)),
            ("effort", nonEmpty(effort)),
            ("envMode", nonEmpty(envMode)),
            ("branch", nonEmpty(branch)),
        ]
        func build(_ prompt: String?) -> String? {
            var components = URLComponents()
            components.scheme = "morph"
            components.host = "code"
            components.path = "/new"
            var items = base.compactMap { name, value in value.map { URLQueryItem(name: name, value: $0) } }
            if let prompt, !prompt.isEmpty { items.append(URLQueryItem(name: "prompt", value: prompt)) }
            if !items.isEmpty { components.queryItems = items }
            // `+` is not escaped by URLComponents but some parsers read it as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            return components.string
        }

        let scalars = Array((nonEmpty(prompt) ?? "").unicodeScalars)
        func promptPrefix(_ count: Int) -> String? {
            guard count > 0 else { return nil }
            var view = String.UnicodeScalarView()
            view.append(contentsOf: scalars[0..<count])
            return String(view)
        }
        if let full = build(promptPrefix(scalars.count)), full.utf8.count <= Self.maxURLBytes {
            return URL(string: full)
        }
        var lo = 0
        var hi = scalars.count
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if let s = build(promptPrefix(mid)), s.utf8.count <= Self.maxURLBytes {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        guard let fitted = build(promptPrefix(lo)), fitted.utf8.count <= Self.maxURLBytes else { return nil }
        return URL(string: fitted)
    }
}
