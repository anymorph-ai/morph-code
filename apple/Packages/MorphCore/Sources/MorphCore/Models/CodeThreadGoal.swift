import Foundation

// Persistent `/goal` state (ENG-7625). Field names follow `morphcode/internal/model/goal.go`; the daemon attaches the
// goal to a thread as optional `goal` and answers `/v1/code/threads/{id}/goal` with `{"goal": ThreadGoal | null}`.

/// Whether a thread goal is being worked on, put on hold, or reached.
public enum CodeThreadGoalStatus: String, Codable, Equatable, Sendable, CaseIterable {
    case active
    case paused
    case completed
}

/// The persistent objective of a thread. While active the daemon restates it in front of every turn's prompt, and
/// `iteration` counts the turns run toward it.
public struct CodeThreadGoal: Codable, Equatable, Sendable {
    public var text: String
    public var status: CodeThreadGoalStatus
    public var criteria: [String]?
    public var iteration: Int
    public var createdAt: String
    public var updatedAt: String

    public init(
        text: String,
        status: CodeThreadGoalStatus = .active,
        criteria: [String]? = nil,
        iteration: Int = 0,
        createdAt: String,
        updatedAt: String
    ) {
        self.text = text
        self.status = status
        self.criteria = criteria
        self.iteration = iteration
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case text, status, criteria, iteration, createdAt, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decode(String.self, forKey: .text)
        status = try c.decode(CodeThreadGoalStatus.self, forKey: .status)
        criteria = try c.decodeIfPresent([String].self, forKey: .criteria)
        iteration = try c.decodeIfPresent(Int.self, forKey: .iteration) ?? 0
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
    }

    public var isActive: Bool { status == .active }

    /// Slash commands the composer recognizes; mirrors Go's `ParseGoalSlashCommand`.
    public static func parseSlashCommand(_ raw: String) -> (action: CodeGoalSlashAction, arg: String)? {
        let p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let command = "/goal"
        guard p.count >= command.count,
              p.prefix(command.count).lowercased() == command
        else { return nil }
        var rest = String(p.dropFirst(command.count))
        if let first = rest.unicodeScalars.first, !CharacterSet.whitespacesAndNewlines.contains(first) {
            // `/goals` or `/goalx` is a different command.
            return nil
        }
        rest = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.isEmpty { return (.status, "") }
        switch rest.lowercased() {
        case "status": return (.status, "")
        case "pause": return (.pause, "")
        case "resume": return (.resume, "")
        case "done", "complete": return (.done, "")
        case "clear": return (.clear, "")
        default: return (.set, rest)
        }
    }
}

/// `{"goal": ThreadGoal | null}` returned by every `/v1/code/threads/{id}/goal` endpoint.
public struct CodeThreadGoalEnvelope: Codable, Equatable, Sendable {
    public let goal: CodeThreadGoal?

    public init(goal: CodeThreadGoal?) {
        self.goal = goal
    }
}

/// Body of `PUT` (all fields) and `PATCH` (only the fields to change) `/v1/code/threads/{id}/goal`.
public struct CodeThreadGoalRequest: Codable, Equatable, Sendable {
    public var text: String?
    public var criteria: [String]?
    public var status: CodeThreadGoalStatus?

    public init(text: String? = nil, criteria: [String]? = nil, status: CodeThreadGoalStatus? = nil) {
        self.text = text
        self.criteria = criteria
        self.status = status
    }
}

/// What a `/goal` slash command asks the daemon to do; raw values match the daemon's `action`.
public enum CodeGoalSlashAction: String, Codable, Equatable, Sendable {
    case set
    case status
    case pause
    case resume
    case done
    case clear
}
