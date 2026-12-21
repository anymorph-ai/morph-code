import Foundation
import Observation
import os
import MorphCore
#if os(macOS)
import AppKit
import SystemConfiguration
#endif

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

#if os(macOS)
extension MorphThemeMode {
    /// The app-wide appearance for this mode; `nil` follows the system.
    var appKitAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    /// Applies the mode to every window, sheet and nested hosting view through `NSApp.appearance` alone. macOS
    /// does not use SwiftUI's `preferredColorScheme`: going from Dark back to System there resets the window but
    /// leaves the hosting view's `colorScheme` dark, which keeps `NSViewRepresentable` hosts (the tab deck, Code's
    /// warm panes) pinned to Dark Aqua.
    @MainActor
    func applyToApplication() {
        guard let app = NSApp else { return }
        let target = appKitAppearance
        if app.appearance?.name != target?.name {
            app.appearance = target
        }
    }
}
#endif

/// Visual grouping of sections in the settings dialog sidebar.
public enum MorphSettingsSectionGroup: String, CaseIterable, Identifiable, Hashable {
    case app
    case ai
    case workspace

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .app: return L("App")
        case .ai: return L("AI · Models")
        case .workspace: return L("Workspace")
        }
    }

    public var sections: [MorphSettingsSection] {
        MorphSettingsSection.allCases.filter { $0.group == self }
    }
}

/// Sections of the settings dialog, grouped into three categories down its left side.
public enum MorphSettingsSection: String, CaseIterable, Identifiable, Hashable {
    case general
    case notifications
    case providers
    case harness
    case skills
    case memory
    case archivedSessions

    public var id: String { rawValue }

    public var group: MorphSettingsSectionGroup {
        switch self {
        case .general, .notifications:
            return .app
        case .providers:
            return .ai
        case .harness, .skills, .memory, .archivedSessions:
            return .workspace
        }
    }

    public var title: String {
        switch self {
        case .general: return L("General")
        case .notifications: return L("Notifications")
        case .providers: return L("Providers & Models")
        case .harness: return L("Harness & MCP")
        case .skills: return L("Skills")
        case .memory: return L("Memory")
        case .archivedSessions: return L("Archived Threads")
        }
    }

    public var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .notifications: return "bell"
        case .providers: return "cpu"
        case .harness: return "wrench.and.screwdriver"
        case .skills: return "book.closed"
        case .memory: return "brain.head.profile"
        case .archivedSessions: return "archivebox"
        }
    }

    /// Resolves both current raw values and legacy deep-link identifiers.
    public static func fromDeepLink(_ raw: String) -> MorphSettingsSection? {
        if let exact = MorphSettingsSection(rawValue: raw) {
            return exact
        }
        switch raw.lowercased() {
        case "engine", "usage", "models", "orchestrator", "ai_accounts", "aiaccounts", "providers":
            return .providers
        case "harness", "code_environment", "codeenvironment", "connections":
            return .harness
        case "archived_threads", "archivedthreads", "archived_sessions":
            return .archivedSessions
        case "skill", "skills":
            return .skills
        case "memory":
            return .memory
        default:
            return nil
        }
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

/// Background event emitted for desktop/iOS user notifications and optional completion sounds.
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

    /// A button on the notice, such as Undo after an archive or a snooze.
    public struct Action {
        public let title: String
        /// The shortcut that does the same, shown beside the title on a Mac: "⌘Z".
        public let shortcutHint: String?
        public let perform: @MainActor () -> Void

        public init(title: String, shortcutHint: String? = nil, perform: @escaping @MainActor () -> Void) {
            self.title = title
            self.shortcutHint = shortcutHint
            self.perform = perform
        }
    }

    public let id = UUID()
    public let kind: Kind
    public let text: String
    public var action: Action? = nil
    /// Seconds the notice stays. Nil keeps the default: 3 for info and 8 for an error.
    public var duration: Double? = nil

    public static func == (lhs: MorphNotice, rhs: MorphNotice) -> Bool {
        lhs.id == rhs.id
    }
}

/// An action the member can still take back while its notice shows, from the notice's Undo or with ⌘Z.
/// Code archives undo one at a time. Snoozes and Team actions keep their batch behavior.
public struct MorphUndoOffer {
    /// Seconds the notice and ⌘Z offer the undo.
    public static let window: Double = 5

    public enum Action {
        /// Morph Code threads snoozed, as they were before.
        case codeSnooze(UndoBatch<CodeThread>)
        /// Consecutive Code archive or restore actions, newest last.
        case codeArchive(CodeArchiveUndo, archived: Bool)
    }

    public let noticeId: UUID
    public let action: Action
    public let expiresAt: Date
}

/// What Morph Code's main area shows: the open thread or the scheduled tasks (Codex's automations).
public enum CodeDestination: Hashable, Sendable {
    case threads
    case scheduled
}

/// What the scheduled task editor opens on: a task to change, or a new task that runs in a thread.
public struct CodeScheduleDraft: Identifiable {
    public let id = UUID()
    public var schedule: CodeSchedule?
    public var threadId: String?
}

/// Connection lifecycle of a live thread's SSE stream, used to render T3-style connecting/syncing indicators
/// for remote Mac threads while the relay or stream is re-establishing.
public enum CodeLiveStreamState: Equatable, Sendable {
    case connecting
    case connected
    case reconnecting
}

/// An immutable finalized Markdown chunk committed from a streaming Code note block via
/// `MorphStreamingMarkdown.advanceStableSplit(in:fromUTF8Offset:)`.
public struct CodeLiveStableBlock: Equatable, Identifiable, Sendable {
    public let id: String
    public let blockId: String
    public let markdown: String

    public init(id: String, blockId: String, markdown: String) {
        self.id = id
        self.blockId = blockId
        self.markdown = markdown
    }
}

/// Precomputed incremental Markdown split for the currently streaming Code text block so views render completed
/// paragraphs from cache and only re-parse the stabilized trailing paragraph on each 33ms tick.
public struct CodeLiveStreamingTextState: Equatable, Sendable {
    public let blockId: String
    public let stableBlocks: [CodeLiveStableBlock]
    public let liveTail: String
    public let stabilizedLiveTail: String

    public init(
        blockId: String,
        stableBlocks: [CodeLiveStableBlock],
        liveTail: String,
        stabilizedLiveTail: String
    ) {
        self.blockId = blockId
        self.stableBlocks = stableBlocks
        self.liveTail = liveTail
        self.stabilizedLiveTail = stabilizedLiveTail
    }
}

/// A turn running on a Morph Code thread. Stream events update its timeline at once, and the copy views read is
/// published at most every 33 ms while visible (and deferred entirely while offscreen so background threads incur
/// zero SwiftUI layout or Markdown work).
@MainActor
@Observable
public final class CodeLiveRun {
    /// Stable view identity across draft thread creation and server handoff so submit animations never restart.
    public let launchId = UUID()
    public var threadId: String
    /// The request until the server stores it as the thread's user message and its upward entrance has settled.
    public var pendingPrompt: String?
    public var pendingImages: [CodeImageAttachment]
    /// The passages quoted with `pendingPrompt`, shown above it until the server stores the request.
    public var pendingQuotes: [CodeQuote]
    /// Server-assigned user message id matching `pendingPrompt`, used to avoid a duplicate bubble during handoff.
    public var submittedMessageId: String?
    /// The model and effort the request was sent with, so a switch shows above it before the server stores it.
    public let pendingModel: String?
    public let pendingEffort: CodeReasoningEffort?
    /// Monotonic local creation time used to settle the submit animation before handoff, unaffected by server snapshot timestamps.
    @ObservationIgnored public let launchedAt: Date
    public private(set) var startedAt: Date
    public private(set) var entries: [CodeTurnBlock] = []
    /// The approval the turn waits on.
    public private(set) var approval: CodeApproval?
    /// The interactive Ask/Answer card the turn waits on.
    public private(set) var question: CodeUserQuestion?
    public private(set) var activity = L("Working..")
    /// Set immediately when the user presses Stop so the UI responds on frame 1 before the server settles.
    public var isCancelling = false {
        didSet {
            if isCancelling != oldValue {
                if isVisible {
                    refreshRenderSnapshot()
                } else {
                    hasDeferredPublish = true
                }
            }
        }
    }
    /// Tracks whether the thread's live SSE stream is attached, connecting, or reconnecting.
    public var streamState: CodeLiveStreamState = .connecting
    /// True while `POST /messages` is still in flight alongside a pre-connected SSE stream.
    @ObservationIgnored public var isSubmitting = false
    /// True until the initial `ready` frame from a pre-connected SSE stream has been consumed (or the stream retries),
    /// so an idle `ready` emitted before `POST /messages` landed on the server never aborts the in-flight turn.
    @ObservationIgnored public var awaitingPreConnectReady = false
    /// True once any live turn event (delta, step, thinking, account_routed, done, error) has arrived for this run.
    @ObservationIgnored public var sawLiveTurnEvent = false
    /// True when a pre-connect `ready` frame reported a non-running status and was deferred during submit.
    @ObservationIgnored public var ignoredNonRunningReady = false
    /// True when this run attached to a turn started outside this device (another device, schedule, or queued turn).
    @ObservationIgnored public var isExternallyAttached = false
    /// True once an externally attached run has observed or loaded the turn's user prompt into `codeMessagesByThread`.
    @ObservationIgnored public var hasSyncedAttachedTurnPrompt = false

    /// Precomputed snapshot updated once per 33ms publish so SwiftUI bodies do not recompute `liveLayout`,
    /// `liveStatus`, `liveProvider`, `usesBrowser`, `subagentTree`, or incremental Markdown splits on every render.
    public struct RenderSnapshot: Sendable {
        public let layout: CodeLiveTurnLayout
        public let status: String
        public let provider: String?
        public let usesBrowser: Bool
        public let mascotState: MorphMascotState
        public let revision: Int
        public let stepItemsRevision: Int
        public let streamingTextState: CodeLiveStreamingTextState?

        public init(
            layout: CodeLiveTurnLayout,
            status: String,
            provider: String?,
            usesBrowser: Bool,
            mascotState: MorphMascotState,
            revision: Int,
            stepItemsRevision: Int = 0,
            streamingTextState: CodeLiveStreamingTextState? = nil
        ) {
            self.layout = layout
            self.status = status
            self.provider = provider
            self.usesBrowser = usesBrowser
            self.mascotState = mascotState
            self.revision = revision
            self.stepItemsRevision = stepItemsRevision
            self.streamingTextState = streamingTextState
        }

        public static let empty = RenderSnapshot(
            layout: CodeLiveTurnLayout(feedItems: [], isStreamingText: false, htmlPreviews: [], secretRequests: [], liveImages: []),
            status: L("Working.."),
            provider: nil,
            usesBrowser: false,
            mascotState: .thinking,
            revision: 0,
            stepItemsRevision: 0,
            streamingTextState: nil
        )
    }

    public private(set) var renderSnapshot: RenderSnapshot = .empty
    /// Coarse live mascot pose updated only on state transitions so menu-bar observers stay idle during token streaming.
    public private(set) var mascotState: MorphMascotState = .thinking

    /// Precomputed `CodeSubagentTree` cached across pure text-delta ticks and rebuilt only when step blocks change.
    @ObservationIgnored internal private(set) var cachedSubagentTree = CodeSubagentTree(items: [])

    /// Whether the turn has driven a browser, so its cloud tab is worth watching.
    public var usesBrowser: Bool {
        stickyUsesBrowser || renderSnapshot.usesBrowser
    }

    /// Computes the current activity line on demand (e.g. for sidebar hover tooltips) without forcing 30Hz updates on offscreen runs.
    public var currentActivity: String {
        if !hasDeferredPublish {
            return activity
        }
        return CodeTurnSummary.activity(timeline.entries, approval: timeline.approval, question: timeline.question)
    }

    /// True while either `MorphAppState` marks this thread visible (selected thread / open inspector tab) or an active view holds a visibility token.
    public var isVisible: Bool {
        appDrivenVisible || visibleConsumerCount > 0
    }

    /// Lock-protected visibility snapshot readable off `@MainActor` by the background SSE stream delta batcher.
    public nonisolated var isVisibleSnapshot: Bool {
        visibilityLock.withLock { $0 }
    }

    @ObservationIgnored var onMascotStateChanged: (@MainActor () -> Void)?
    @ObservationIgnored var onUsesBrowserBecameTrue: (@MainActor () -> Void)?

    @ObservationIgnored private var appDrivenVisible = true
    @ObservationIgnored private var visibleConsumerCount = 0
    @ObservationIgnored private var hasDeferredPublish = false
    @ObservationIgnored private var stickyUsesBrowser = false
    @ObservationIgnored private let visibilityLock = OSAllocatedUnfairLock(initialState: true)

    @ObservationIgnored private var timeline = CodeLiveTimeline()
    @ObservationIgnored private var publishGate = CodeLivePublishGate(minInterval: 0.033)
    @ObservationIgnored private var publishTask: Task<Void, Never>?
    @ObservationIgnored private var renderRevision = 0
    @ObservationIgnored private var stepItemsRevision = 0
    @ObservationIgnored private var cachedStepGroups: [[CodeTurnBlock]] = []
    @ObservationIgnored private var stepsDirty = false

    private struct StreamingSplitCursor {
        var blockId: String
        var committedUTF8Offset: Int
        var lastFullUTF8Count: Int
        var stableBlocks: [CodeLiveStableBlock]
        var liveTail: String
        var stabilizedLiveTail: String
    }
    @ObservationIgnored private var streamingSplitCursor: StreamingSplitCursor?

    public init(
        threadId: String,
        pendingPrompt: String? = nil,
        pendingImages: [CodeImageAttachment] = [],
        pendingQuotes: [CodeQuote] = [],
        pendingModel: String? = nil,
        pendingEffort: CodeReasoningEffort? = nil,
        startedAt: Date = Date(),
        isExternallyAttached: Bool = false
    ) {
        self.threadId = threadId
        self.pendingPrompt = pendingPrompt
        self.pendingImages = pendingImages
        self.pendingQuotes = pendingQuotes
        self.pendingModel = pendingModel
        self.pendingEffort = pendingEffort
        self.launchedAt = Date()
        self.startedAt = startedAt
        self.isExternallyAttached = isExternallyAttached
    }

    /// Driven by `MorphAppState` whenever selection or inspector tabs change so background runs stop publishing at 30fps.
    public func setVisible(_ visible: Bool) {
        let wasVisible = isVisible
        appDrivenVisible = visible
        updateVisibilitySnapshot(wasVisible: wasVisible)
    }

    /// Marks this run as actively rendered by a view (e.g. an independent secondary window or visible pane).
    public func beginVisibleObservation() {
        let wasVisible = isVisible
        visibleConsumerCount += 1
        updateVisibilitySnapshot(wasVisible: wasVisible)
    }

    /// Releases a view visibility token acquired via `beginVisibleObservation()`.
    public func endVisibleObservation() {
        let wasVisible = isVisible
        visibleConsumerCount = max(0, visibleConsumerCount - 1)
        updateVisibilitySnapshot(wasVisible: wasVisible)
    }

    private func updateVisibilitySnapshot(wasVisible: Bool) {
        let nowVisible = isVisible
        visibilityLock.withLock { $0 = nowVisible }
        if !wasVisible && nowVisible && hasDeferredPublish {
            hasDeferredPublish = false
            publish()
        } else if !nowVisible {
            publishTask?.cancel()
            publishTask = nil
        }
    }

    func apply(_ event: CodeStreamEvent) {
        applyBatch([event])
    }

    func applyBatch(_ events: [CodeStreamEvent]) {
        guard !events.isEmpty else { return }
        let previousCount = timeline.entryCount
        var shouldPublishNow = false
        var sawBrowserStep = false
        var sawStructuralChange = false
        var sawProseDelta = false
        let now = Date()

        for event in events {
            timeline.apply(event)
            if event.type == "snapshot" {
                streamingSplitCursor = nil
                stepsDirty = true
                sawStructuralChange = true
                if let started = event.message.flatMap({ MorphPalette.parseDate($0.createdAt) }) {
                    startedAt = started
                }
                if !stickyUsesBrowser, timeline.entries.contains(where: { CodeStepKind(block: $0) == .browser }) {
                    sawBrowserStep = true
                }
            } else if event.type == "delta" {
                sawProseDelta = true
            } else if event.type != "thinking" {
                stepsDirty = true
                sawStructuralChange = true
                if !stickyUsesBrowser, let block = event.block, CodeStepKind(block: block) == .browser {
                    sawBrowserStep = true
                }
            }
            if publishGate.shouldPublishImmediately(
                eventType: event.type,
                previousEntryCount: previousCount,
                newEntryCount: timeline.entryCount,
                now: now
            ) {
                shouldPublishNow = true
            }
        }

        if sawBrowserStep && !stickyUsesBrowser {
            stickyUsesBrowser = true
            onUsesBrowserBecameTrue?()
        }

        if !isVisible {
            if approval != timeline.approval {
                approval = timeline.approval
            }
            if question != timeline.question {
                question = timeline.question
            }
            if sawStructuralChange {
                let list = timeline.entries
                let layout = CodeTurnSummary.liveLayout(list)
                let nextMascot = MorphMascotState.forCodeLiveTurn(
                    entries: list,
                    approval: approval,
                    question: question,
                    isCancelling: isCancelling,
                    hasPendingSecret: layout.hasPendingSecret,
                    hasBrowserHandoff: false,
                    isStreamingText: layout.isStreamingText
                )
                updateMascotStateIfChanged(nextMascot)
            } else if sawProseDelta && mascotState == .thinking && approval == nil && question == nil && !isCancelling {
                updateMascotStateIfChanged(.writing)
            }
            hasDeferredPublish = true
            publishTask?.cancel()
            publishTask = nil
            return
        }

        if shouldPublishNow {
            publish(at: now)
        } else {
            schedulePublish(delay: publishGate.remainingDelay(at: now))
        }
    }

    /// Publish the card, status line and mascot together, before the decision round trip.
    func setApprovalDismissed(_ dismissed: Bool, id: String) {
        if dismissed {
            timeline.dismissApproval(id: id)
        } else {
            timeline.undoApprovalDismissal(id: id)
        }
        guard approval != timeline.approval else { return }
        if isVisible {
            publish()
        } else {
            approval = timeline.approval
            hasDeferredPublish = true
        }
    }

    /// Shows a request sent into the running turn at once, before the server echoes it back.
    func addPendingInput(id: String, content: String, quotes: [CodeQuote] = []) {
        timeline.addPendingInput(id: id, content: content, quotes: quotes)
        stepsDirty = true
        if isVisible {
            publish()
        } else {
            hasDeferredPublish = true
        }
    }

    /// Takes back a request the running turn did not take.
    func removePendingInput(id: String) {
        timeline.removePendingInput(id: id)
        stepsDirty = true
        if isVisible {
            publish()
        } else {
            hasDeferredPublish = true
        }
    }

    private func schedulePublish(delay: TimeInterval) {
        guard publishTask == nil else { return }
        let waitNs = max(1_000_000, UInt64((delay * 1_000_000_000).rounded()))
        publishTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: waitNs)
            guard !Task.isCancelled else { return }
            self?.publish()
        }
    }

    private func publish(at now: Date = Date()) {
        publishTask?.cancel()
        publishTask = nil
        hasDeferredPublish = false
        publishGate.recordPublish(at: now)
        let nextEntries = timeline.entries
        entries = nextEntries
        if approval != timeline.approval {
            approval = timeline.approval
        }
        if question != timeline.question {
            question = timeline.question
        }
        let current = CodeTurnSummary.activity(nextEntries, approval: timeline.approval, question: timeline.question)
        if current != activity {
            activity = current
        }
        refreshRenderSnapshot(entries: nextEntries)
    }

    private func updateMascotStateIfChanged(_ nextMascotState: MorphMascotState) {
        if mascotState != nextMascotState {
            mascotState = nextMascotState
            onMascotStateChanged?()
        }
    }

    private func advanceStreamingTextState(for layout: CodeLiveTurnLayout) -> CodeLiveStreamingTextState? {
        guard layout.isStreamingText,
              case .note(let block)? = layout.feedItems.last else {
            streamingSplitCursor = nil
            return nil
        }
        let fullText = block.content ?? ""
        let fullUTF8Count = fullText.utf8.count
        if fullUTF8Count == 0 {
            streamingSplitCursor = StreamingSplitCursor(
                blockId: block.id,
                committedUTF8Offset: 0,
                lastFullUTF8Count: 0,
                stableBlocks: [],
                liveTail: "",
                stabilizedLiveTail: ""
            )
            return CodeLiveStreamingTextState(
                blockId: block.id,
                stableBlocks: [],
                liveTail: "",
                stabilizedLiveTail: ""
            )
        }
        var cursor: StreamingSplitCursor
        if let existing = streamingSplitCursor,
           existing.blockId == block.id,
           fullUTF8Count >= existing.lastFullUTF8Count,
           existing.committedUTF8Offset <= fullUTF8Count {
            if fullUTF8Count == existing.lastFullUTF8Count {
                return CodeLiveStreamingTextState(
                    blockId: existing.blockId,
                    stableBlocks: existing.stableBlocks,
                    liveTail: existing.liveTail,
                    stabilizedLiveTail: existing.stabilizedLiveTail
                )
            }
            cursor = existing
        } else {
            cursor = StreamingSplitCursor(
                blockId: block.id,
                committedUTF8Offset: 0,
                lastFullUTF8Count: 0,
                stableBlocks: [],
                liveTail: "",
                stabilizedLiveTail: ""
            )
        }
        let parts = MorphStreamingMarkdown.advanceStableSplit(in: fullText, fromUTF8Offset: cursor.committedUTF8Offset)
        if !parts.newlyCommitted.isEmpty {
            let chunk = CodeLiveStableBlock(
                id: "\(block.id)#\(cursor.stableBlocks.count)",
                blockId: block.id,
                markdown: parts.newlyCommitted
            )
            cursor.stableBlocks.append(chunk)
            cursor.committedUTF8Offset = parts.nextUTF8Offset
        }
        if !cursor.liveTail.isByteEqual(to: parts.liveTail) {
            cursor.liveTail = parts.liveTail
            cursor.stabilizedLiveTail = parts.liveTail.isEmpty ? "" : MorphStreamingMarkdown.stabilize(parts.liveTail)
        }
        cursor.lastFullUTF8Count = fullUTF8Count
        streamingSplitCursor = cursor
        return CodeLiveStreamingTextState(
            blockId: cursor.blockId,
            stableBlocks: cursor.stableBlocks,
            liveTail: cursor.liveTail,
            stabilizedLiveTail: cursor.stabilizedLiveTail
        )
    }

    public func refreshRenderSnapshot(entries sourceEntries: [CodeTurnBlock]? = nil) {
        let list = sourceEntries ?? entries
        let layout = CodeTurnSummary.liveLayout(list)
        if stepsDirty || sourceEntries != nil {
            stepsDirty = false
            var stepGroups: [[CodeTurnBlock]] = []
            for item in layout.feedItems {
                if case .steps(let steps) = item {
                    stepGroups.append(steps)
                }
            }
            if stepGroups != cachedStepGroups {
                cachedStepGroups = stepGroups
                cachedSubagentTree = CodeSubagentTree(items: layout.feedItems)
                stepItemsRevision &+= 1
            }
        }
        let streamingTextState = advanceStreamingTextState(for: layout)
        renderRevision &+= 1
        let nextMascotState = MorphMascotState.forCodeLiveTurn(
            entries: list,
            approval: approval,
            question: question,
            isCancelling: isCancelling,
            hasPendingSecret: layout.hasPendingSecret,
            hasBrowserHandoff: false,
            isStreamingText: layout.isStreamingText
        )
        updateMascotStateIfChanged(nextMascotState)
        let usesBrowserNow = stickyUsesBrowser || list.contains { CodeStepKind(block: $0) == .browser }
        if usesBrowserNow && !stickyUsesBrowser {
            stickyUsesBrowser = true
            onUsesBrowserBecameTrue?()
        }
        renderSnapshot = RenderSnapshot(
            layout: layout,
            status: CodeTurnSummary.liveStatus(
                entries: list,
                approval: approval,
                question: question,
                isCancelling: isCancelling
            ),
            provider: CodeTurnSummary.liveProvider(
                entries: list,
                approval: approval,
                question: question,
                isCancelling: isCancelling
            ),
            usesBrowser: usesBrowserNow,
            mascotState: nextMascotState,
            revision: renderRevision,
            stepItemsRevision: stepItemsRevision,
            streamingTextState: streamingTextState
        )
    }
}

/// Per-thread scroll and render-window restoration state kept off `@Observable` so warm-deck evictions never lose
/// reading position or expanded history window.
public struct CodeThreadScrollState: Equatable, Sendable {
    public var isPinnedToBottom: Bool
    public var offsetY: CGFloat
    public var anchorMessageId: String?
    public var visibleMessageLimit: Int

    public init(
        isPinnedToBottom: Bool = true,
        offsetY: CGFloat = 0,
        anchorMessageId: String? = nil,
        visibleMessageLimit: Int = 12
    ) {
        self.isPinnedToBottom = isPinnedToBottom
        self.offsetY = offsetY
        self.anchorMessageId = anchorMessageId
        self.visibleMessageLimit = visibleMessageLimit
    }
}

/// Per-thread observable box isolating a single Code conversation pane inside the warm deck so mutations to other
/// threads, background prefetches, or Find queries never invalidate inactive mounted panes.
@MainActor
@Observable
public final class CodeThreadBox {
    public let threadId: String
    public var thread: CodeThread?
    public var messagesRevision = 0
    public var liveRun: CodeLiveRun? {
        didSet {
            let next = liveRun != nil
            if hasLiveRun != next {
                hasLiveRun = next
            }
        }
    }
    public private(set) var hasLiveRun = false
    public var approvals: [CodeApproval] = []
    public var isLoadingOlder = false
    public var mediaRevision = 0
    public var isHydrated = false
    public var isLoadingMessages = false
    public var isSelected = false
    public var usage: CodeTokenUsage?
    public var hasMoreFromServer = false
    public var hasSyncedOnce = false
    public var loadError: String?
    public var pendingQuestions: [CodeUserQuestion] = []
    public var isLocal = true
    public var isSnoozed = false
    public var hasOverviewContent = false
    public var submitScrollTrigger = 0

    public init(threadId: String) {
        self.threadId = threadId
    }
}

/// Per-subagent observable box isolating a single right-inspector subagent tab from unrelated subagent metadata updates.
@MainActor
@Observable
public final class CodeSubagentBox {
    public let subagentThreadId: String
    public var meta: CodeSubagentTabMeta?
    public var thread: CodeThread?
    public var isLoading = false

    public init(subagentThreadId: String) {
        self.subagentThreadId = subagentThreadId
    }
}

/// Per-terminal observable box isolating a single interactive PTY session so 30Hz terminal snapshots never fan out
/// across unrelated terminal tabs or inspector panes.
@MainActor
@Observable
public final class CodeTerminalBox {
    public let key: String
    public var output: String = ""
    public var styledLines: [TerminalStyledLine] = []
    public var revision: Int = 0
    public var mouseMode: TerminalMouseMode = .none
    public var sgrMouse: Bool = false
    public var cursor: CodeTerminalCursorState? = nil

    public init(key: String) {
        self.key = key
    }
}

/// Cached subagent tab metadata keyed by subagent thread ID so inspector tab strips do not scan parent turn blocks
/// or subscribe to 30fps live-run entries.
public struct CodeSubagentTabMeta: Equatable, Sendable {
    public let parentThreadId: String
    public let subagentThreadId: String
    public let role: String?
    public let model: String?
    public let effort: CodeReasoningEffort?
    public let status: String
    public let isRunning: Bool
    public let summary: String?

    public init(
        parentThreadId: String,
        subagentThreadId: String,
        role: String?,
        model: String? = nil,
        effort: CodeReasoningEffort? = nil,
        status: String,
        isRunning: Bool,
        summary: String?
    ) {
        self.parentThreadId = parentThreadId
        self.subagentThreadId = subagentThreadId
        self.role = role
        self.model = model
        self.effort = effort
        self.status = status
        self.isRunning = isRunning
        self.summary = summary
    }
}

