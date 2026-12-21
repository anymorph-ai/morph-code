import Foundation

/// Execution mode for a managed preview server:
/// - `dev`: lightweight frontend-only dev server (lazy route transform + instant HMR, pooled across sessions with auto-sleep/wake)
/// - `static`: one-shot build followed by zero-Node Go static file serving (~0 MB resident RAM)
public enum CodePreviewMode: String, Codable, Sendable, CaseIterable, Hashable {
    case dev
    case `static`

    public var label: String {
        switch self {
        case .dev: return L("Live HMR")
        case .static: return L("Static (0 RAM)")
        }
    }
}

/// Lifecycle state reported by `morphcode`'s managed preview runtime.
public enum CodePreviewSessionState: String, Codable, Sendable, Hashable {
    case starting
    case building
    case ready
    case sleeping
    case error
    case stopped

    public var isActive: Bool {
        self == .starting || self == .building || self == .ready
    }

    public var isTransitioning: Bool {
        self == .starting || self == .building
    }

    /// True when the preview has an active stable proxy URL (live or sleeping auto-wake).
    public var isAvailable: Bool {
        isActive || self == .sleeping
    }
}

/// One discovered or `morph.json`-configured preview target for a repository.
public struct CodePreviewPreset: Codable, Sendable, Equatable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let cwd: String?
    public let command: String?
    public let buildCommand: String?
    public let distDir: String?
    public let path: String?
    public let readyPath: String?
    public let mode: String?
    public let idleTimeoutSeconds: Int?
    public let source: String?

    public init(
        id: String,
        name: String,
        cwd: String? = nil,
        command: String? = nil,
        buildCommand: String? = nil,
        distDir: String? = nil,
        path: String? = nil,
        readyPath: String? = nil,
        mode: String? = nil,
        idleTimeoutSeconds: Int? = nil,
        source: String? = nil
    ) {
        self.id = id
        self.name = name
        self.cwd = cwd
        self.command = command
        self.buildCommand = buildCommand
        self.distDir = distDir
        self.path = path
        self.readyPath = readyPath
        self.mode = mode
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.source = source
    }

    public var defaultMode: CodePreviewMode {
        mode?.lowercased() == "static" ? .static : .dev
    }

    /// Whether this preset can run in static (0-Node-RAM) mode.
    public var supportsStaticMode: Bool {
        if defaultMode == .static { return true }
        if let build = buildCommand, !build.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        if let dist = distDir, !dist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        return false
    }

    /// Whether this preset can run in live HMR dev mode.
    public var supportsDevMode: Bool {
        if let cmd = command, !cmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        return false
    }
}

/// Snapshot of one managed preview server in the daemon's multi-session pool.
public struct CodePreviewSession: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let projectId: String
    public let threadId: String?
    public let branch: String?
    public let worktree: Bool
    public let cwd: String
    public let presetId: String
    public let presetName: String
    public let mode: CodePreviewMode
    public let state: CodePreviewSessionState
    public let url: String?
    public let baseUrl: String?
    public let path: String?
    public let port: Int?
    public let pid: Int?
    public let rssBytes: Int64?
    public let idleTimeoutSeconds: Int?
    public let startedAt: String?
    public let readyAt: String?
    public let lastActivityAt: String?
    public let error: String?
    public let logs: String?

    public init(
        id: String,
        projectId: String,
        threadId: String? = nil,
        branch: String? = nil,
        worktree: Bool = false,
        cwd: String,
        presetId: String,
        presetName: String,
        mode: CodePreviewMode,
        state: CodePreviewSessionState,
        url: String? = nil,
        baseUrl: String? = nil,
        path: String? = nil,
        port: Int? = nil,
        pid: Int? = nil,
        rssBytes: Int64? = nil,
        idleTimeoutSeconds: Int? = nil,
        startedAt: String? = nil,
        readyAt: String? = nil,
        lastActivityAt: String? = nil,
        error: String? = nil,
        logs: String? = nil
    ) {
        self.id = id
        self.projectId = projectId
        self.threadId = threadId
        self.branch = branch
        self.worktree = worktree
        self.cwd = cwd
        self.presetId = presetId
        self.presetName = presetName
        self.mode = mode
        self.state = state
        self.url = url
        self.baseUrl = baseUrl
        self.path = path
        self.port = port
        self.pid = pid
        self.rssBytes = rssBytes
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.startedAt = startedAt
        self.readyAt = readyAt
        self.lastActivityAt = lastActivityAt
        self.error = error
        self.logs = logs
    }

    private enum CodingKeys: String, CodingKey {
        case id, projectId, threadId, branch, worktree, cwd, presetId, presetName, mode, state
        case url, baseUrl, path, port, pid, rssBytes, idleTimeoutSeconds
        case startedAt, readyAt, lastActivityAt, error, logs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        projectId = try c.decode(String.self, forKey: .projectId)
        threadId = try c.decodeIfPresent(String.self, forKey: .threadId)
        branch = try c.decodeIfPresent(String.self, forKey: .branch)
        worktree = try c.decodeIfPresent(Bool.self, forKey: .worktree) ?? false
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd) ?? ""
        presetId = try c.decodeIfPresent(String.self, forKey: .presetId) ?? ""
        presetName = try c.decodeIfPresent(String.self, forKey: .presetName) ?? ""
        let rawMode = (try c.decodeIfPresent(String.self, forKey: .mode) ?? "dev").lowercased()
        mode = CodePreviewMode(rawValue: rawMode) ?? .dev
        let rawState = (try c.decodeIfPresent(String.self, forKey: .state) ?? "stopped").lowercased()
        state = CodePreviewSessionState(rawValue: rawState) ?? .stopped
        url = try c.decodeIfPresent(String.self, forKey: .url)
        baseUrl = try c.decodeIfPresent(String.self, forKey: .baseUrl)
        path = try c.decodeIfPresent(String.self, forKey: .path)
        port = try c.decodeIfPresent(Int.self, forKey: .port)
        pid = try c.decodeIfPresent(Int.self, forKey: .pid)
        rssBytes = try c.decodeIfPresent(Int64.self, forKey: .rssBytes)
        idleTimeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .idleTimeoutSeconds)
        startedAt = try c.decodeIfPresent(String.self, forKey: .startedAt)
        readyAt = try c.decodeIfPresent(String.self, forKey: .readyAt)
        lastActivityAt = try c.decodeIfPresent(String.self, forKey: .lastActivityAt)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        logs = try c.decodeIfPresent(String.self, forKey: .logs)
    }

    /// Compact memory string for the preview status pill (e.g., "0 MB", "~0 MB", "184 MB", "1.1 GB").
    public var formattedMemory: String? {
        if state == .sleeping {
            return "0 MB"
        }
        if mode == .static && state == .ready {
            return "~0 MB"
        }
        guard let bytes = rssBytes, bytes > 0 else { return nil }
        return Self.formatBytes(bytes)
    }

    public static func formatBytes(_ bytes: Int64) -> String {
        let mb = Double(bytes) / (1024.0 * 1024.0)
        if mb >= 1024.0 {
            return String(format: "%.1f GB", mb / 1024.0)
        }
        return "\(max(1, Int(mb.rounded()))) MB"
    }
}

/// Response from `GET /v1/code/preview/status` and `POST /v1/code/preview/start`.
public struct CodePreviewStatusResponse: Codable, Sendable, Equatable {
    public let presets: [CodePreviewPreset]
    public let defaultPreset: String?
    /// The managed preview matching the queried project/thread, if active or sleeping.
    public let session: CodePreviewSession?
    /// The most recently active managed preview globally on the daemon (legacy fallback).
    public let activeSession: CodePreviewSession?
    /// All live and sleeping managed preview sessions in the daemon's pool.
    public let sessions: [CodePreviewSession]
    /// Number of currently live Node/dev preview processes consuming a pool slot.
    public let liveDevCount: Int
    /// Maximum concurrent live dev server slots before idle/background sessions auto-sleep.
    public let maxLiveDevSlots: Int
    /// Sum of RSS bytes across all live preview processes in the pool.
    public let totalRssBytes: Int64

    public init(
        presets: [CodePreviewPreset] = [],
        defaultPreset: String? = nil,
        session: CodePreviewSession? = nil,
        activeSession: CodePreviewSession? = nil,
        sessions: [CodePreviewSession] = [],
        liveDevCount: Int = 0,
        maxLiveDevSlots: Int = 0,
        totalRssBytes: Int64 = 0
    ) {
        self.presets = presets
        self.defaultPreset = defaultPreset
        self.session = session
        self.activeSession = activeSession
        self.sessions = sessions
        self.liveDevCount = liveDevCount
        self.maxLiveDevSlots = maxLiveDevSlots
        self.totalRssBytes = totalRssBytes
    }

    private enum CodingKeys: String, CodingKey {
        case presets, defaultPreset, session, activeSession
        case sessions, liveDevCount, maxLiveDevSlots, totalRssBytes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        presets = try c.decodeIfPresent([CodePreviewPreset].self, forKey: .presets) ?? []
        defaultPreset = try c.decodeIfPresent(String.self, forKey: .defaultPreset)
        session = try c.decodeIfPresent(CodePreviewSession.self, forKey: .session)
        activeSession = try c.decodeIfPresent(CodePreviewSession.self, forKey: .activeSession)
        sessions = try c.decodeIfPresent([CodePreviewSession].self, forKey: .sessions) ?? []
        liveDevCount = try c.decodeIfPresent(Int.self, forKey: .liveDevCount) ?? 0
        maxLiveDevSlots = try c.decodeIfPresent(Int.self, forKey: .maxLiveDevSlots) ?? 0
        totalRssBytes = try c.decodeIfPresent(Int64.self, forKey: .totalRssBytes) ?? 0
    }
}

/// Payload for `POST /v1/code/preview/start`.
public struct CodePreviewStartRequest: Encodable, Sendable, Equatable {
    public let projectId: String
    public let threadId: String?
    public let presetId: String?
    public let mode: String?
    public let path: String?
    public let forceRestart: Bool?
    public let idleTimeoutSeconds: Int?
    public let waitReadyMs: Int?

    public init(
        projectId: String,
        threadId: String? = nil,
        presetId: String? = nil,
        mode: CodePreviewMode? = nil,
        path: String? = nil,
        forceRestart: Bool? = nil,
        idleTimeoutSeconds: Int? = nil,
        waitReadyMs: Int? = 2500
    ) {
        self.projectId = projectId
        self.threadId = threadId
        self.presetId = presetId
        self.mode = mode?.rawValue
        self.path = path
        self.forceRestart = forceRestart
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.waitReadyMs = waitReadyMs
    }
}

public struct CodePreviewStopResponse: Decodable, Sendable, Equatable {
    public let stopped: Bool

    public init(stopped: Bool) {
        self.stopped = stopped
    }
}

public struct CodePreviewHeartbeatResponse: Decodable, Sendable, Equatable {
    public let session: CodePreviewSession
}

public struct CodePreviewLogsResponse: Decodable, Sendable, Equatable {
    public let sessionId: String
    public let state: CodePreviewSessionState
    public let error: String?
    public let logs: String

    private enum CodingKeys: String, CodingKey {
        case sessionId, state, error, logs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId) ?? ""
        let rawState = (try c.decodeIfPresent(String.self, forKey: .state) ?? "stopped").lowercased()
        state = CodePreviewSessionState(rawValue: rawState) ?? .stopped
        error = try c.decodeIfPresent(String.self, forKey: .error)
        logs = try c.decodeIfPresent(String.self, forKey: .logs) ?? ""
    }
}

/// Identifies a preview tab popped out into its own standalone macOS window (for multi-monitor layouts).
public struct CodePreviewWindowTarget: Codable, Sendable, Equatable, Hashable {
    public let tabId: String
    public let projectId: String
    public let threadId: String?

    public init(tabId: String, projectId: String, threadId: String?) {
        self.tabId = tabId
        self.projectId = projectId
        self.threadId = threadId
    }
}
