import Foundation

/// A member-owned, cross-repo sidebar folder of Morph Code threads (ENG-7627).
/// A thread belongs to at most one group; deleting a group leaves its threads untouched.
public struct CodeThreadGroup: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let memberId: String?
    public var name: String
    public var sortOrder: Int
    public var collapsed: Bool
    public var threadIds: [String]
    public let createdAt: String
    public var updatedAt: String

    public init(
        id: String,
        memberId: String? = nil,
        name: String,
        sortOrder: Int = 0,
        collapsed: Bool = false,
        threadIds: [String] = [],
        createdAt: String,
        updatedAt: String
    ) {
        self.id = id
        self.memberId = memberId
        self.name = name
        self.sortOrder = sortOrder
        self.collapsed = collapsed
        self.threadIds = threadIds
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, memberId, name, sortOrder, collapsed, threadIds, createdAt, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        memberId = try c.decodeIfPresent(String.self, forKey: .memberId)
        name = try c.decode(String.self, forKey: .name)
        sortOrder = try c.decodeIfPresent(Int.self, forKey: .sortOrder) ?? 0
        collapsed = try c.decodeIfPresent(Bool.self, forKey: .collapsed) ?? false
        threadIds = try c.decodeIfPresent([String].self, forKey: .threadIds) ?? []
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
    }
}

/// `GET /v1/code/thread-groups` response.
public struct CodeThreadGroupListResponse: Codable, Equatable, Sendable {
    public let groups: [CodeThreadGroup]

    public init(groups: [CodeThreadGroup]) {
        self.groups = groups
    }
}

/// Single-group response from `POST`, `PATCH` and the membership `PUT` / `DELETE` routes.
public struct CodeThreadGroupResponse: Codable, Equatable, Sendable {
    public let group: CodeThreadGroup

    public init(group: CodeThreadGroup) {
        self.group = group
    }
}

/// Decides which threads belong in the sidebar's Working section: threads that are busy on their own
/// and need nothing from the member. Threads that are put away or blocked on the member stay out.
public enum CodeSidebarWorkingClassifier {
    public static func isWorking(
        thread: CodeThread,
        hasActiveRun: Bool,
        hasPendingApproval: Bool,
        hasPendingQuestion: Bool,
        hasError: Bool
    ) -> Bool {
        if isSet(thread.archivedAt) || isSet(thread.settledAt) { return false }
        if isSet(thread.snoozedUntil) || isSet(thread.snoozedScheduleId) { return false }
        if hasPendingApproval || hasPendingQuestion || hasError { return false }
        let status = normalizedStatus(thread)
        if status == "error" || status == "failed" { return false }
        return hasActiveRun || status == "running" || hasActivePRWatch(thread)
    }

    /// Keep an optimistic run in the same slot after the server updates its timestamp.
    /// Only new entries take the front; always render the latest thread values.
    public static func displayOrder(_ threads: [CodeThread], previousIds: [String]) -> [CodeThread] {
        guard threads.count > 1, !previousIds.isEmpty else { return threads }
        var byId = Dictionary(uniqueKeysWithValues: threads.map { ($0.id, $0) })
        let retained = previousIds.compactMap { byId.removeValue(forKey: $0) }
        return threads.filter { byId[$0.id] != nil } + retained
    }

    /// Splits `threads` into the primary list and the Working list, preserving relative order in each.
    public static func partition(
        _ threads: [CodeThread],
        isWorking: (CodeThread) -> Bool
    ) -> (primary: [CodeThread], working: [CodeThread]) {
        var primary: [CodeThread] = []
        var working: [CodeThread] = []
        for thread in threads {
            if isWorking(thread) {
                working.append(thread)
            } else {
                primary.append(thread)
            }
        }
        return (primary, working)
    }

    /// True when any linked PR is still being watched (CI / review follow-up in progress).
    public static func hasActivePRWatch(_ thread: CodeThread) -> Bool {
        (thread.linkedPRs ?? []).contains { $0.watched == true }
    }

    private static func normalizedStatus(_ thread: CodeThread) -> String {
        thread.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func isSet(_ value: String?) -> Bool {
        !(value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Display rules for rows inside the sidebar's Working section.
public enum CodeSidebarWorkingRowPolicy: Sendable {
    public static let showsProjectSubtitleKey = "morph.code.workingShowsProjectSubtitle"
    public static let defaultShowsProjectSubtitle = true

    /// Returns the project subtitle to render under a Working row title, or `nil` when hidden for compact rows.
    public static func displayedSubtitle(
        projectName: String?,
        showsProjectSubtitle: Bool
    ) -> String? {
        guard showsProjectSubtitle else { return nil }
        return normalized(projectName)
    }

    /// Surfaces the project name on hover only when the subtitle row is hidden.
    public static func hoverTooltip(
        projectName: String?,
        showsProjectSubtitle: Bool
    ) -> String? {
        guard !showsProjectSubtitle else { return nil }
        return normalized(projectName)
    }

    private static func normalized(_ value: String?) -> String? {
        let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
