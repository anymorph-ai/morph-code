import Foundation
import Observation
import MorphCore

public enum MorphThemeMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .system: return L("System")
        case .light: return L("Light")
        case .dark: return L("Dark")
        }
    }
}

/// Sections of the Morph Code settings dialog.
public enum MorphSettingsSection: String, CaseIterable, Identifiable, Hashable {
    case general
    case notifications
    case providers
    case harness

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .general: return L("General")
        case .notifications: return L("Notifications")
        case .providers: return L("Providers & Models")
        case .harness: return L("Harness & MCP")
        }
    }

    public var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .notifications: return "bell"
        case .providers: return "cpu"
        case .harness: return "wrench.and.screwdriver"
        }
    }
}

/// One interactive terminal tab inside a project or worktree scope.
public struct CodeTerminalTab: Identifiable, Equatable, Sendable {
    public let id: String
    public var title: String
    public let sessionKey: String

    public init(id: String = UUID().uuidString, title: String, sessionKey: String) {
        self.id = id
        self.title = title
        self.sessionKey = sessionKey
    }
}

/// Snapshot of cursor and dimensions for rendering a live interactive terminal view.
public struct CodeTerminalCursorState: Equatable, Sendable {
    public var row: Int
    public var column: Int
    public var visible: Bool
    public var columns: Int
    public var rows: Int
    public var isAlternateScreen: Bool

    public init(row: Int = 0, column: Int = 0, visible: Bool = true, columns: Int = 100, rows: Int = 28, isAlternateScreen: Bool = false) {
        self.row = row
        self.column = column
        self.visible = visible
        self.columns = columns
        self.rows = rows
        self.isAlternateScreen = isAlternateScreen
    }
}

/// Request to open a workspace file in the code reader, optionally scrolled to a 1-based line number.
public struct CodeFileOpenRequest: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let projectId: String
    public let threadId: String?
    public let path: String
    public let line: Int?
    public let isLocal: Bool

    public init(projectId: String, threadId: String?, path: String, line: Int? = nil, isLocal: Bool = true) {
        self.projectId = projectId
        self.threadId = threadId
        self.path = path
        self.line = line
        self.isLocal = isLocal
    }
}

/// Background event emitted for macOS desktop notifications and optional completion sounds.
public struct CodeNotificationEvent: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case turnCompleted
        case turnFailed
        case approvalRequired
        case questionRequired
    }

    public let kind: Kind
    public let threadId: String
    public let title: String
    public let subtitle: String?
    public let body: String

    public init(kind: Kind, threadId: String, title: String, subtitle: String? = nil, body: String) {
        self.kind = kind
        self.threadId = threadId
        self.title = title
        self.subtitle = subtitle
        self.body = body
    }
}

public struct MorphNotice: Identifiable, Equatable {
    public enum Kind: Equatable {
        case info
        case error
    }

    public let id = UUID()
    public let kind: Kind
    public let text: String
}

/// What Morph Code's main area shows: the open thread or scheduled tasks.
public enum CodeDestination: Hashable, Sendable {
    case threads
    case scheduled
}

/// What the scheduled task editor opens on: an existing task or a new task draft.
public struct CodeScheduleDraft: Identifiable {
    public let id = UUID()
    public var schedule: CodeSchedule?
    public var threadId: String?
}

/// A turn running on a Morph Code thread. Stream events update its timeline immediately, and published snapshots
/// are throttled to ~66 ms so active streaming stays smooth.
@MainActor
@Observable
public final class CodeLiveRun {
    public let launchId = UUID()
    public var threadId: String
    public var pendingPrompt: String?
    public var pendingImages: [CodeImageAttachment]
    public var submittedMessageId: String?
    public let pendingModel: String?
    public let pendingEffort: CodeReasoningEffort?
    @ObservationIgnored public let launchedAt: Date
    public private(set) var startedAt: Date
    public private(set) var entries: [CodeTurnBlock] = []
    public internal(set) var approval: CodeApproval?
    public private(set) var question: CodeUserQuestion?
    public private(set) var activity = L("Working..")
    public var isCancelling = false

    @ObservationIgnored private var timeline = CodeLiveTimeline()
    @ObservationIgnored private var isPublishScheduled = false

    public init(
        threadId: String,
        pendingPrompt: String? = nil,
        pendingImages: [CodeImageAttachment] = [],
        pendingModel: String? = nil,
        pendingEffort: CodeReasoningEffort? = nil,
        startedAt: Date = Date()
    ) {
        self.threadId = threadId
        self.pendingPrompt = pendingPrompt
        self.pendingImages = pendingImages
        self.pendingModel = pendingModel
        self.pendingEffort = pendingEffort
        self.launchedAt = Date()
        self.startedAt = startedAt
    }

    func apply(_ event: CodeStreamEvent) {
        timeline.apply(event)
        switch event.type {
        case "snapshot":
            if let started = event.message.flatMap({ MorphPalette.parseDate($0.createdAt) }) {
                startedAt = started
            }
            publish()
        case "approval_required", "approval_decided", "question_required", "question_answered":
            publish()
        default:
            schedulePublish()
        }
    }

    func addPendingInput(id: String, content: String) {
        timeline.addPendingInput(id: id, content: content)
        publish()
    }

    func removePendingInput(id: String) {
        timeline.removePendingInput(id: id)
        publish()
    }

    private func schedulePublish() {
        guard !isPublishScheduled else { return }
        isPublishScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(66))
            self?.publish()
        }
    }

    private func publish() {
        isPublishScheduled = false
        entries = timeline.entries
        if approval != timeline.approval {
            approval = timeline.approval
        }
        if question != timeline.question {
            question = timeline.question
        }
        let current = CodeTurnSummary.activity(timeline.entries, approval: timeline.approval, question: timeline.question)
        if current != activity {
            activity = current
        }
    }
}
