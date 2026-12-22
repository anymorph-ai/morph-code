import Foundation
import Observation
import os
import AppKit
import SystemConfiguration
import MorphCore

@MainActor
@Observable
public final class MorphAppState {
    // Navigation (pure local-first Morph Code)
    public var appMode: MorphAppMode = .code
    enum CommandPaletteMode { case search, shortcuts }
    var commandPaletteMode: CommandPaletteMode?
    public var isCommandPalettePresented: Bool {
        get { commandPaletteMode != nil }
        set { commandPaletteMode = newValue ? .search : nil }
    }
    public var isSettingsPresented = false
    public var settingsSection: MorphSettingsSection = .general
    public var isSidebarVisible = true
    public var themeMode: MorphThemeMode = .system {
        didSet {
            UserDefaults.standard.set(themeMode.rawValue, forKey: Self.savedThemeModeKey)
            themeMode.applyToApplication()
        }
    }
    /// The theme the last `themeMode` change saved; System when none was.
    static var savedThemeMode: MorphThemeMode {
        UserDefaults.standard.string(forKey: savedThemeModeKey).flatMap(MorphThemeMode.init(rawValue:)) ?? .system
    }
    public var appLanguage: MorphAppLanguage = MorphLocalization.preference {
        didSet {
            guard appLanguage != oldValue else { return }
            MorphLocalization.setLanguage(appLanguage)
            Task { [weak self] in
                await self?.refreshCodeStateQuietly()
            }
        }
    }
    public var effectiveLocale: Locale {
        _ = appLanguage
        return MorphLocalization.effectiveLocale
    }

    // Morph Code workspace state (projects, threads, parallel streaming, schedules, workflows, providers)
    @ObservationIgnored var suppressCodeStateDiskCache = false
    /// Coarse boolean mirroring `localCodeState != nil` so UI strips do not observe the entire local snapshot.
    public internal(set) var hasLocalCodeState = false
    public internal(set) var localCodeState: MorphCodeStateSnapshot? {
        didSet {
            let hasLocal = localCodeState != nil
            if hasLocalCodeState != hasLocal {
                hasLocalCodeState = hasLocal
            }
            rebuildCodeCaches()
            if !suppressCodeStateDiskCache, let localCodeState {
                store.cacheMacCodeStateAsync(localCodeState)
            }
        }
    }
    // Precomputed O(1) derived Morph Code collections rebuilt when localCodeState changes.
    var localProjectIds: Set<String> = []
    @ObservationIgnored var suppressLocalThreadIdsDidSet = false
    var localThreadIds: Set<String> = [] {
        didSet {
            guard !suppressLocalThreadIdsDidSet, !codeThreadBoxes.isEmpty else { return }
            for (tid, box) in codeThreadBoxes {
                let next = localThreadIds.contains(tid)
                if box.isLocal != next {
                    box.isLocal = next
                }
            }
        }
    }
    var localScheduleIds: Set<String> = []
    /// Enabled schedule IDs that still have an upcoming run, updated with equality guards in `rebuildCodeCaches()`.
    public internal(set) var activeCodeScheduleIds: Set<String> = []
    /// Scalar Code badge & menu-bar states decoupled from `codeCatalogIndex` so chrome never redraws on unrelated thread updates.
    public internal(set) var codePendingApprovalCount = 0
    public internal(set) var codeAttentionCount = 0
    public internal(set) var codeHighestAttentionStatus: CodeThreadVisualStatus? = nil
    public internal(set) var codeNotifiedAttentionCount = 0
    public internal(set) var codeMenuBarMascotState: MorphMascotState = .idle
    public internal(set) var codeLiveRunCount = 0
    public internal(set) var codeProjects: [CodeProject] = []
    public internal(set) var codeListedProjectIds: [String: String] = [:]
    public internal(set) var codeFolderProjects: [CodeProject] = []
    /// The sibling repository the git inspector targets per project. Absent means the primary workspace.
    var selectedCodeRepoIdByProject: [String: String] = [:]
    /// The project whose Manage Repositories sheet is open.
    var multiRepoSheetProjectId: String? = nil
    @ObservationIgnored var suppressCodeThreadsDidSet = false
    /// Threads without their `usage`, which `codeThreadUsage` holds. A running turn reports its usage every second or
    /// so, and those reports leave these lists, and the views that read them, unchanged.
    public internal(set) var codeThreads: [CodeThread] = [] {
        didSet {
            guard !suppressCodeThreadsDidSet else { return }
            var byId: [String: CodeThread] = [:]
            byId.reserveCapacity(codeThreads.count)
            for thread in codeThreads {
                byId[thread.id] = thread
            }
            codeThreadsById = byId
            codeThreadsVersion &+= 1
            for (tid, box) in codeThreadBoxes {
                let next = byId[tid] ?? _codeSubagentThreadsById[tid]
                if box.thread != next {
                    box.thread = next
                }
            }
        }
    }
    var visibleCodeThreads: [CodeThread] = []
    public internal(set) var listedCodeThreads: [CodeThread] = []
    public internal(set) var archivedCodeThreads: [CodeThread] = []
    public internal(set) var snoozedCodeThreads: [CodeThread] = []
    /// Each thread's side chats, newest first. They stay in `codeThreads` but out of every list, search and triage.
    public internal(set) var codeSideChatsByParent: [String: [CodeThread]] = [:]
    /// Read-only subagent child threads fetched on demand for right inspector tabs; kept out of `codeThreads`.
    public internal(set) var codeSubagentThreadsById: [String: CodeThread] = [:] {
        didSet {
            for (tid, box) in codeSubagentBoxes {
                let next = codeSubagentThreadsById[tid]
                if box.thread != next {
                    box.thread = next
                }
            }
            for (tid, box) in codeThreadBoxes where codeThreadsById[tid] == nil {
                let next = codeSubagentThreadsById[tid]
                if box.thread != next {
                    box.thread = next
                }
            }
        }
    }

    /// Pre-indexed snapshot of Code threads, projects, schedules, groups, and attention status rebuilt in `rebuildCodeCaches()`.
    public internal(set) var codeCatalogIndex: CodeCatalogIndex = .empty
    /// Dirty-gating version counters and cached signature so `rebuildCodeCatalogIndex()` skips redundant work.
    @ObservationIgnored var codeThreadsVersion: UInt64 = 0
    @ObservationIgnored var codeProjectsVersion: UInt64 = 0
    @ObservationIgnored var codeSchedulesVersion: UInt64 = 0
    @ObservationIgnored var codeThreadGroupsVersion: UInt64 = 0
    struct CodeCatalogInputSignature: Equatable {
        var threadsVersion: UInt64
        var projectsVersion: UInt64
        var schedulesVersion: UInt64
        var groupsVersion: UInt64
        var approvalCounts: [String: Int]
        var questionCounts: [String: Int]
        var liveRunIds: Set<String>
        var stickyThreadId: String?
        var stickyStatus: CodeThreadVisualStatus?
        var snoozeClockTick: Int
    }
    @ObservationIgnored var lastCodeCatalogSignature: CodeCatalogInputSignature?
    /// Coalesces rapid `ready` / minor thread SSE updates over a 100ms window into one `rebuildCodeCaches()` pass.
    @ObservationIgnored var pendingMinorLocalThreadUpdates: [String: CodeThread] = [:]
    @ObservationIgnored var minorThreadUpdateFlushTask: Task<Void, Never>?
    /// Gating for `refreshCodeThreadGroups()` (in-flight dedup + 60s TTL).
    @ObservationIgnored var inFlightCodeThreadGroupsRefreshTask: Task<Void, Never>?
    @ObservationIgnored var lastCodeThreadGroupsRefreshAt: Date?
    /// Active scroll flag & prefetch cooldowns preventing cancel/restart churn during scrolling or burst pushes.
    @ObservationIgnored public var isCodeScrolling = false
    @ObservationIgnored var lastLocalBridgePrefetchAt: Date?
    @ObservationIgnored var lastSQLitePrewarmAt: Date?
    /// O(1) thread lookup index rebuilt in `rebuildCodeCaches()` and maintained on single-thread mutations.
    @ObservationIgnored var codeThreadsById: [String: CodeThread] = [:]
    /// Per-thread isolated observable boxes kept off `@Observable` so warm-deck panes only observe their own thread.
    @ObservationIgnored var codeThreadBoxes: [String: CodeThreadBox] = [:]
    /// Per-subagent isolated observable boxes kept off `@Observable` so subagent tabs observe only their own subagent.
    @ObservationIgnored var codeSubagentBoxes: [String: CodeSubagentBox] = [:]
    /// Per-terminal isolated observable boxes kept off `@Observable` so 30Hz PTY snapshots never fan out across tabs.
    @ObservationIgnored var codeTerminalBoxes: [String: CodeTerminalBox] = [:]
    @ObservationIgnored var codeTerminalLastPreviewDetectAt: [String: Date] = [:]
    /// In-flight file/image loads keyed by cache key to deduplicate concurrent view requests.
    @ObservationIgnored var inFlightCodeFileLoads: [String: Task<Data?, Never>] = [:]
    @ObservationIgnored var codeFileSearchSeq: UInt64 = 0
    @ObservationIgnored var codeGitPRsSearchTask: Task<Void, Never>?
    @ObservationIgnored var codeGitPRsSearchSeq: [String: UInt64] = [:]
    @ObservationIgnored var codeGitPRTasks: [String: Task<Void, Never>] = [:]
    /// Per-thread scroll & render-window restoration state (LRU 100) kept off `@Observable`.
    @ObservationIgnored var codeScrollStateByThread: [String: CodeThreadScrollState] = [:]
    @ObservationIgnored var codeScrollStateOrder: [String] = []
    @ObservationIgnored var codeHoverPrewarmTask: Task<Void, Never>?
    @ObservationIgnored var codeAdjacentPrewarmTask: Task<Void, Never>?
    @ObservationIgnored var codeSidebarSearchTask: Task<Void, Never>?
    @ObservationIgnored var codeSkillsFetchedAtByProject: [String: Date] = [:]
    @ObservationIgnored var cachedLocalBridgeTransport: URLSessionMorphTransport?
    @ObservationIgnored var cachedLocalBridgeToken: String?
    @ObservationIgnored var cachedLocalBridgeBaseURL: String?
    @ObservationIgnored var localBridgeReloadDebounceTask: Task<Void, Never>?
    @ObservationIgnored var localBridgeReloadCoalescer = CodeWorkspaceEventCoalescer(quietDelay: 0.15, maxWait: 0.35)
    /// O(1) subagent tab metadata keyed by subagent thread ID so inspector tabs do not subscribe to 30fps live runs.
    public internal(set) var codeSubagentMetaByThreadId: [String: CodeSubagentTabMeta] = [:] {
        didSet {
            guard !codeSubagentBoxes.isEmpty else { return }
            for (tid, box) in codeSubagentBoxes {
                let next = codeSubagentMetaByThreadId[tid]
                if box.meta != next {
                    box.meta = next
                }
            }
        }
    }

    /// Computes whether a parent thread has any Overview side-chat content using backing storage
    /// so lazy `codeThreadBox(for:)` creation never registers global dictionary observation dependencies.
    func computeHasCodeOverviewContent(for parentId: String) -> Bool {
        let sides = _codeSideChatsByParent[parentId] ?? []
        guard !sides.isEmpty else { return false }
        for side in sides {
            if !CodeOverviewSupport.isUnaskedSideChat(side) { return true }
            if _codeLiveRuns[side.id] != nil || side.status == "running" { return true }
            if !(codeMessagesStorage[side.id]?.isEmpty ?? true) { return true }
            let draftKey = CodeComposerDraftKey.thread(side.id)
            if _codeDraftsByKey[draftKey]?.text.hasNonWhitespaceContent == true { return true }
        }
        return false
    }

    /// Returns the isolated observable box for a single Code thread, creating it lazily without invalidating other panes.
    /// Reads `@ObservationTracked` backing storage directly on cold creation so views calling `codeThreadBox(for:)`
    /// never register accidental subscriptions on global dictionaries even on their first render frame.
    public func codeThreadBox(for threadId: String) -> CodeThreadBox {
        if let existing = codeThreadBoxes[threadId] {
            return existing
        }
        let box = CodeThreadBox(threadId: threadId)
        let thread = codeThreadsById[threadId]
            ?? _codeSubagentThreadsById[threadId]
            ?? _codeThreads.first(where: { $0.id == threadId })
        box.thread = thread
        box.messagesRevision = _codeMessagesRevisionByThread[threadId] ?? 0
        box.liveRun = _codeLiveRuns[threadId]
        box.approvals = _codeApprovalsByThread[threadId] ?? []
        box.isLoadingOlder = _loadingOlderCodeThreadIds.contains(threadId)
        box.mediaRevision = _codeMediaRevisionByThread[threadId] ?? 0
        box.isHydrated = codeMessagesStorage[threadId] != nil
        box.isLoadingMessages = _codeLoadingMessageThreadIds.contains(threadId)
        box.isSelected = _selectedCodeThreadId == threadId
        box.usage = _codeThreadUsage[threadId]
        box.hasMoreFromServer = _codeThreadHasMoreByThread[threadId] ?? false
        box.hasSyncedOnce = _codeSyncedMessageThreadIds.contains(threadId)
        box.loadError = _codeMessageLoadErrorByThread[threadId]
        box.pendingQuestions = _pendingCodeQuestionsByThread[threadId] ?? []
        box.isLocal = true
        box.isSnoozed = thread.map { $0.isSnoozed(now: Date(), activeScheduleIds: _activeCodeScheduleIds) } ?? false
        box.hasOverviewContent = computeHasCodeOverviewContent(for: threadId)
        codeThreadBoxes[threadId] = box
        return box
    }

    /// Returns the isolated observable box for a single subagent thread or tool-call ID.
    public func codeSubagentBox(for subagentThreadId: String) -> CodeSubagentBox {
        if let existing = codeSubagentBoxes[subagentThreadId] {
            return existing
        }
        let box = CodeSubagentBox(subagentThreadId: subagentThreadId)
        box.meta = _codeSubagentMetaByThreadId[subagentThreadId]
        box.thread = _codeSubagentThreadsById[subagentThreadId]
        box.isLoading = _codeLoadingMessageThreadIds.contains(subagentThreadId)
        codeSubagentBoxes[subagentThreadId] = box
        return box
    }

    /// Returns the isolated observable box for a single interactive terminal session key.
    public func codeTerminalBox(for key: String) -> CodeTerminalBox {
        if let existing = codeTerminalBoxes[key] {
            return existing
        }
        let box = CodeTerminalBox(key: key)
        codeTerminalBoxes[key] = box
        return box
    }

    /// Saves a thread's scroll and render-window restoration state in an off-`@Observable` bounded LRU (100 threads).
    public func saveCodeScrollState(_ state: CodeThreadScrollState, for threadId: String) {
        guard !threadId.isEmpty else { return }
        codeScrollStateByThread[threadId] = state
        if let idx = codeScrollStateOrder.firstIndex(of: threadId) {
            codeScrollStateOrder.remove(at: idx)
        }
        codeScrollStateOrder.append(threadId)
        while codeScrollStateOrder.count > 100 {
            let evicted = codeScrollStateOrder.removeFirst()
            codeScrollStateByThread.removeValue(forKey: evicted)
        }
    }

    public func codeScrollState(for threadId: String) -> CodeThreadScrollState? {
        codeScrollStateByThread[threadId]
    }

    /// Resolves a thread by id in O(1) across regular threads, side chats, and on-demand subagent threads.
    public func codeThread(id: String) -> CodeThread? {
        codeThreadsById[id] ?? codeSubagentThreadsById[id] ?? codeThreads.first(where: { $0.id == id })
    }

    /// The side chat the Side Chat panel shows for each thread.
    public internal(set) var codeOpenSideChatByParent: [String: String] = [:] {
        didSet {
            guard !codeThreadBoxes.isEmpty else { return }
            for (parentId, box) in codeThreadBoxes where oldValue[parentId] != codeOpenSideChatByParent[parentId] {
                let next = computeHasCodeOverviewContent(for: parentId)
                if box.hasOverviewContent != next {
                    box.hasOverviewContent = next
                }
            }
        }
    }
    /// The side chat whose composer takes the focus as soon as it is on screen.
    public internal(set) var codeSideChatFocusRequest: String?
    /// In-flight side chat tab bind tasks keyed by tab ID, coalescing pane `.task` auto-bind with explicit opens.
    @ObservationIgnored var codeBindingSideChatTasks: [String: Task<CodeThread?, Never>] = [:]
    /// Thread IDs where the user explicitly folded the inline Overview panel.
    public var codeOverviewHiddenThreadIds: Set<String> = []
    /// Whether the user explicitly summoned the floating Overview overlay via `⌥⌘O` or the header button.
    public var isCodeOverviewExplicitlyShown = false
    /// Current width of Morph Code's main conversation canvas on macOS, driving inline-side vs. overlay placement.
    public var codeOverviewCanvasWidth: CGFloat = 0
    public internal(set) var reviewCodeThreads: [CodeThread] = []
    /// Each thread's context usage, which only the composer's context meter shows.
    @ObservationIgnored var suppressCodeThreadUsageDidSet = false
    public internal(set) var codeThreadUsage: [String: CodeTokenUsage] = [:] {
        didSet {
            guard !suppressCodeThreadUsageDidSet, !codeThreadBoxes.isEmpty else { return }
            for (tid, box) in codeThreadBoxes {
                let next = codeThreadUsage[tid]
                if box.usage != next {
                    box.usage = next
                }
            }
        }
    }
    /// Local morphcode daemon version as its workspace last reported it.
    public internal(set) var localCodeDaemonVersion: String?
    public internal(set) var codeApprovals: [CodeApproval] = []
    /// Pre-indexed approvals by threadId so sidebar rows and headers avoid O(T×A) scans.
    public internal(set) var codeApprovalsByThread: [String: [CodeApproval]] = [:]
    public internal(set) var pendingCodeApprovalCountByThread: [String: Int] = [:]
    /// Pending interactive questions from `/v1/code/state` snapshots, indexed by threadId.
    @ObservationIgnored var suppressPendingCodeQuestionsDidSet = false
    public internal(set) var pendingCodeQuestionsByThread: [String: [CodeUserQuestion]] = [:] {
        didSet {
            guard !suppressPendingCodeQuestionsDidSet, !codeThreadBoxes.isEmpty else { return }
            for (tid, box) in codeThreadBoxes {
                let next = pendingCodeQuestionsByThread[tid] ?? []
                if box.pendingQuestions != next {
                    box.pendingQuestions = next
                }
            }
        }
    }
    public internal(set) var codeArtifacts: [CodeArtifact] = []
    public internal(set) var codeAccounts: [CodeAccountView] = []
    public internal(set) var codeSchedules: [CodeSchedule] = []
    public internal(set) var codeWorkflows: [CodeWorkflowDefinition] = []
    public internal(set) var codeWorkflowRuns: [CodeWorkflowRun] = []
    /// Scheduled tasks whose Run Now is on its way, so each menu that offers it waits.
    public internal(set) var codeSchedulesStartingRun: Set<String> = []
    /// Webhook workflows whose token is being rotated, so each place that offers it waits.
    public internal(set) var codeWorkflowsRotatingToken: Set<String> = []
    /// Cross-repo thread groups, hydrated from SQLite first and refreshed from the local daemon.
    public internal(set) var codeThreadGroups: [CodeThreadGroup] = []
    /// The sidebar's Working section starts collapsed and remembers the user's choice.
    public var isCodeWorkingSectionCollapsed: Bool = UserDefaults.standard.object(forKey: "ai.anymorph.morphcode.workingSectionCollapsed") as? Bool ?? true {
        didSet { UserDefaults.standard.set(isCodeWorkingSectionCollapsed, forKey: "ai.anymorph.morphcode.workingSectionCollapsed") }
    }
    /// Whether rows in the sidebar's Working section show their project name subtitle below the title.
    public var codeWorkingShowsProjectSubtitle: Bool = UserDefaults.standard.object(forKey: CodeSidebarWorkingRowPolicy.showsProjectSubtitleKey) as? Bool ?? CodeSidebarWorkingRowPolicy.defaultShowsProjectSubtitle {
        didSet { UserDefaults.standard.set(codeWorkingShowsProjectSubtitle, forKey: CodeSidebarWorkingRowPolicy.showsProjectSubtitleKey) }
    }
    /// The group name dialog's subject: a new group (optionally seeded with a thread) or a rename.
    public var codeThreadGroupNameRequest: CodeThreadGroupNameRequest?
    public internal(set) var codeSwarmsByThreadId: [String: CodeSwarmState] = [:]
    var cachedLocalCodeModels: [CodeModelOption] = CodeModelOption.catalog
    /// Tracks recent thread message hydration order so in-memory `codeMessagesByThread` stays bounded (SQLite backs cold threads).
    @ObservationIgnored var codeMessageAccessOrder: [String] = []
    /// Approximate in-memory footprint (bytes) per hydrated thread in `codeMessagesByThread`.
    @ObservationIgnored var codeMessageBytesByThread: [String: Int] = [:]
    /// Background-decoded SQLite messages kept outside `@Observable` so prewarming never triggers SwiftUI redraws.
    @ObservationIgnored var prewarmedCodeMessagesByThread: [String: [CodeMessage]] = [:]
    @ObservationIgnored var prewarmedCodeMessageAccessOrder: [String] = []
    @ObservationIgnored var prewarmedCodeMessageBytesByThread: [String: Int] = [:]
    /// Per-thread artifacts & approvals hydrated on demand when opening archived threads omitted from `/v1/code/state`.
    @ObservationIgnored var hydratedCodeArtifactsByThread: [String: [CodeArtifact]] = [:]
    @ObservationIgnored var hydratedCodeApprovalsByThread: [String: [CodeApproval]] = [:]
    @ObservationIgnored var localSQLitePrewarmTask: Task<Void, Never>?
    @ObservationIgnored var codeCacheMaintenanceTask: Task<Void, Never>?

    // Local morphcode daemon status
    public internal(set) var localBridgeOnline = false
    public internal(set) var isStartingLocalDaemon = false
    @ObservationIgnored var lastLocalBridgeVerifiedAt: Date?
    @ObservationIgnored var localBridgeStart: Task<Bool, Never>?
    @ObservationIgnored var localBridgeTask: Task<Void, Never>?
    public internal(set) var codeSnapshotsByThread: [String: [CodeWorkspaceSnapshot]] = [:]

    nonisolated static let codeRPCSession = URLSessionMorphTransport.makeDedicatedSession(maxConnectionsPerHost: 24, timeoutIntervalForRequest: 30)
    nonisolated static let codeStreamSession = URLSessionMorphTransport.makeDedicatedSession(maxConnectionsPerHost: 32, timeoutIntervalForRequest: 300)
    nonisolated static let localBridgeHealthSession = URLSessionMorphTransport.makeDedicatedSession(maxConnectionsPerHost: 8, timeoutIntervalForRequest: 5)

    // Message hydration & workspace sync tracking
    @ObservationIgnored var codeMessageLoadSeq: [String: Int] = [:]
    @ObservationIgnored var codeMessageAppliedSeq: [String: Int] = [:]
    @ObservationIgnored var codeMessageLoadTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var codeComposerSettingsSaveTasks: [String: Task<Void, Never>] = [:]
    public internal(set) var codeLoadingMessageThreadIds: Set<String> = []
    public internal(set) var codeSyncedMessageThreadIds: Set<String> = [] {
        didSet {
            guard !codeThreadBoxes.isEmpty else { return }
            for (tid, box) in codeThreadBoxes {
                let next = codeSyncedMessageThreadIds.contains(tid)
                if box.hasSyncedOnce != next {
                    box.hasSyncedOnce = next
                }
            }
        }
    }
    @ObservationIgnored var codeSyncedMessageVersions: [String: CodeThread.MessageVersion] = [:]
    @ObservationIgnored var inFlightLocalRefreshTask: Task<Void, Never>?
    @ObservationIgnored var localBridgePrefetchTask: Task<Void, Never>?
    public internal(set) var codeMessageLoadErrorByThread: [String: String] = [:] {
        didSet {
            guard !codeThreadBoxes.isEmpty else { return }
            for (tid, box) in codeThreadBoxes {
                let next = codeMessageLoadErrorByThread[tid]
                if box.loadError != next {
                    box.loadError = next
                }
            }
        }
    }
    @ObservationIgnored var localCodeWorkspaceSyncCount = 0
    public internal(set) var isSyncingLocalCodeWorkspace = false
    @ObservationIgnored var codeFileSearchTask: Task<Void, Never>?
    var codeThreadHistory = CodeThreadHistory()

    // Active selection & composer drafts
    public var selectedCodeThreadId: String? {
        didSet {
            guard selectedCodeThreadId != oldValue else { return }
            if let oldId = oldValue, let box = codeThreadBoxes[oldId], box.isSelected {
                box.isSelected = false
            }
            if let newId = selectedCodeThreadId, let box = codeThreadBoxes[newId], !box.isSelected {
                box.isSelected = true
            }
            if selectedCodeThreadId == nil {
                didUserSelectCodeThread = false
            }
            applyCodeInspectorState(forThreadId: selectedCodeThreadId)
            syncCodeLiveRunVisibility()
        }
    }
    /// The thread the portable handoff sheet is open for.
    public var codeHandoffSheetThreadId: String? = nil
    @ObservationIgnored var didUserSelectCodeThread = false
    public internal(set) var codeNewThread: CodeNewThreadDraft?
    @ObservationIgnored var isCreatingDraftedThread = false

    private static func messageArraysShareBuffer(_ lhs: [CodeMessage], _ rhs: [CodeMessage]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        if lhs.isEmpty { return true }
        let lhsPtr = lhs.withUnsafeBufferPointer(\.baseAddress)
        let rhsPtr = rhs.withUnsafeBufferPointer(\.baseAddress)
        return lhsPtr != nil && lhsPtr == rhsPtr
    }

    /// Monotonically increasing revision per thread bumped whenever `codeMessagesByThread[threadId]` changes,
    /// enabling `Equatable` conversation lists to skip megabyte-scale `[CodeMessage]` comparisons in O(1).
    public private(set) var codeMessagesRevisionByThread: [String: Int] = [:]
    var codeMediaRevisionByThread: [String: Int] = [:] {
        didSet {
            for (tid, rev) in codeMediaRevisionByThread where oldValue[tid] != rev {
                if let box = codeThreadBoxes[tid], box.mediaRevision != rev {
                    box.mediaRevision = rev
                }
            }
        }
    }

    @ObservationIgnored private var codeMessagesStorage: [String: [CodeMessage]] = [:]
    @ObservationIgnored private var suppressCodeMessagesDidSet = false

    /// Unobserved per-thread message reader backed by `@ObservationIgnored` storage.
    public func unobservedCodeMessages(for threadId: String) -> [CodeMessage] {
        codeMessagesStorage[threadId] ?? []
    }

    /// Unobserved emptiness check for a thread's hydrated messages.
    public func hasUnobservedCodeMessages(for threadId: String) -> Bool {
        !(codeMessagesStorage[threadId]?.isEmpty ?? true)
    }

    /// O(1) per-thread message writer that avoids scanning the entire `codeMessagesByThread` dictionary and updates
    /// only the target thread's `CodeThreadBox` and revision counter.
    func setCodeMessages(_ messages: [CodeMessage]?, for threadId: String, precomputedBytes: Int? = nil) {
        let existing = codeMessagesStorage[threadId]
        if let messages {
            if let existing, Self.messageArraysShareBuffer(existing, messages) {
                return
            }
            suppressCodeMessagesDidSet = true
            withMutation(keyPath: \.codeMessagesByThread) {
                codeMessagesStorage[threadId] = messages
            }
            suppressCodeMessagesDidSet = false
            codeMessageBytesByThread[threadId] = precomputedBytes ?? messages.reduce(0) { $0 + $1.estimatedMemoryBytes }
            let nextRev = (codeMessagesRevisionByThread[threadId] ?? 0) &+ 1
            codeMessagesRevisionByThread[threadId] = nextRev
            if let box = codeThreadBoxes[threadId] {
                box.messagesRevision = nextRev
                if !box.isHydrated { box.isHydrated = true }
            }
        } else {
            guard existing != nil else { return }
            let hadContent = !(existing?.isEmpty ?? true)
            suppressCodeMessagesDidSet = true
            withMutation(keyPath: \.codeMessagesByThread) {
                _ = codeMessagesStorage.removeValue(forKey: threadId)
            }
            suppressCodeMessagesDidSet = false
            codeMessageBytesByThread.removeValue(forKey: threadId)
            if hadContent {
                let nextRev = (codeMessagesRevisionByThread[threadId] ?? 0) &+ 1
                codeMessagesRevisionByThread[threadId] = nextRev
                if let box = codeThreadBoxes[threadId] {
                    box.messagesRevision = nextRev
                }
            }
            if let box = codeThreadBoxes[threadId], box.isHydrated {
                box.isHydrated = false
            }
        }
        if let parentId = codeThreadsById[threadId]?.parentThreadId,
           let parentBox = codeThreadBoxes[parentId] {
            let nextHasOverview = computeHasCodeOverviewContent(for: parentId)
            if parentBox.hasOverviewContent != nextHasOverview {
                parentBox.hasOverviewContent = nextHasOverview
            }
        }
    }

    public var codeMessagesByThread: [String: [CodeMessage]] {
        get {
            access(keyPath: \.codeMessagesByThread)
            return codeMessagesStorage
        }
        set {
            let oldValue = codeMessagesStorage
            withMutation(keyPath: \.codeMessagesByThread) {
                codeMessagesStorage = newValue
            }
            guard !suppressCodeMessagesDidSet else { return }
            var bumped: [String] = []
            for (tid, newMsgs) in codeMessagesStorage {
                if let oldMsgs = oldValue[tid], Self.messageArraysShareBuffer(oldMsgs, newMsgs) {
                    continue
                }
                codeMessageBytesByThread[tid] = newMsgs.reduce(0) { $0 + $1.estimatedMemoryBytes }
                bumped.append(tid)
            }
            for (tid, oldMsgs) in oldValue where codeMessagesStorage[tid] == nil {
                codeMessageBytesByThread.removeValue(forKey: tid)
                if !oldMsgs.isEmpty {
                    bumped.append(tid)
                } else if let box = codeThreadBoxes[tid], box.isHydrated {
                    box.isHydrated = false
                }
            }
            if !bumped.isEmpty {
                var next = codeMessagesRevisionByThread
                for tid in bumped {
                    let rev = (next[tid] ?? 0) &+ 1
                    next[tid] = rev
                    if let box = codeThreadBoxes[tid] {
                        box.messagesRevision = rev
                        box.isHydrated = codeMessagesStorage[tid] != nil
                    }
                    if let parentId = codeThreadsById[tid]?.parentThreadId,
                       let parentBox = codeThreadBoxes[parentId] {
                        let nextHasOverview = computeHasCodeOverviewContent(for: parentId)
                        if parentBox.hasOverviewContent != nextHasOverview {
                            parentBox.hasOverviewContent = nextHasOverview
                        }
                    }
                }
                codeMessagesRevisionByThread = next
            }
        }
    }

    @ObservationIgnored private var codeComposerInputStorage = CodeComposerInput()
    public private(set) var codeComposerIsEmpty = true
    public private(set) var codeComposerHasNonWhitespace = false
    public private(set) var codeComposerHasSubmittableText = false
    public private(set) var codeComposerChips: [CodeComposerChip] = []
    public var codeComposerChip: CodeComposerChip? { codeComposerChips.first }
    public private(set) var codeComposerExternalSyncRevision = 0

    public var unobservedCodeComposerInput: CodeComposerInput {
        codeComposerInputStorage
    }

    public var unobservedCodeComposerText: String {
        codeComposerInputStorage.text
    }

    public var unobservedCodeComposerPrompt: String {
        codeComposerInputStorage.prompt
    }

    private func syncCodeComposerCoarseSignals(from input: CodeComposerInput) {
        let nextIsEmpty = input.text.isEmpty && input.chips.isEmpty
        if codeComposerIsEmpty != nextIsEmpty {
            codeComposerIsEmpty = nextIsEmpty
        }
        let nextHasNonWhitespace = input.text.hasNonWhitespaceContent
        if codeComposerHasNonWhitespace != nextHasNonWhitespace {
            codeComposerHasNonWhitespace = nextHasNonWhitespace
        }
        let nextHasSubmittable = input.hasSubmittableText
        if codeComposerHasSubmittableText != nextHasSubmittable {
            codeComposerHasSubmittableText = nextHasSubmittable
        }
        if codeComposerChips != input.chips {
            codeComposerChips = input.chips
        }
    }

    public func setCodeComposerTextFromUser(_ text: String) {
        guard !codeComposerInputStorage.text.isByteEqual(to: text) else { return }
        codeComposerInputStorage.text = text
        syncCodeComposerCoarseSignals(from: codeComposerInputStorage)
    }

    public func setCodeComposerInputProgrammatically(_ input: CodeComposerInput) {
        let changed = codeComposerInputStorage.chips != input.chips
            || !codeComposerInputStorage.text.isByteEqual(to: input.text)
        guard changed else { return }
        withMutation(keyPath: \.codeComposerInput) {
            codeComposerInputStorage = input
        }
        codeComposerTextVersion &+= 1
        codeComposerExternalSyncRevision &+= 1
        syncCodeComposerCoarseSignals(from: input)
    }

    public var codeComposerText: String {
        get { codeComposerInput.prompt }
        set { setCodeComposerInputProgrammatically(CodeComposerInput(prompt: newValue, skills: codeSkills)) }
    }
    var codeComposerInput: CodeComposerInput {
        get {
            access(keyPath: \.codeComposerInput)
            return codeComposerInputStorage
        }
        set {
            setCodeComposerInputProgrammatically(newValue)
        }
    }
    public private(set) var codeComposerTextVersion = 0
    public var codeComposerAttachments: [CodeImageAttachment] = []
    public var codeComposerQuotes: [CodeQuote] = []
    public var codeComposerReferences: [CodeContextReference] = []
    public var codeGitPRsByProject: [String: [CodeGitPRSummary]] = [:]
    public var codeComposerVoiceDictated = false
    public internal(set) var codeComposerFocusRequest = 0
    public var voiceDictationToggleRequest = 0
    var codeQuoteJumpRequest: MorphCodeQuoteJumpRequest?
    @ObservationIgnored var codeQuoteJumpSeq = 0
    @ObservationIgnored var codeQuoteJumpTriggeredAt: Date = .distantPast
    public var codeDraftsByKey: [String: CodeComposerDraft] = [:]
    public var codeNewThreadBaseBranch: String? = nil

    // In-thread Cmd+F find bar state
    public var isCodeThreadFindPresented = false
    public var codeThreadFindQuery = ""
    public var codeThreadFindPendingSelection: CodeThreadFindSelection? = nil
    public var codeThreadFindFocusSeq = 0
    public var codeThreadFindStepSeq = 0
    public var codeThreadFindStepDelta = 0
    public var isCodeThreadFindFieldFocused = false

    // Message pagination & approval rules
    public var codeThreadHasMoreByThread: [String: Bool] = [:] {
        didSet {
            guard !codeThreadBoxes.isEmpty else { return }
            for (tid, box) in codeThreadBoxes {
                let next = codeThreadHasMoreByThread[tid] ?? false
                if box.hasMoreFromServer != next {
                    box.hasMoreFromServer = next
                }
            }
        }
    }
    public var codeThreadTotalCountByThread: [String: Int] = [:]
    @ObservationIgnored var codeThreadOmittedOlderCountByThread: [String: Int] = [:]
    public internal(set) var loadingOlderCodeThreadIds: Set<String> = []
    public var isLoadingOlderCodeMessages: Bool {
        selectedCodeThreadId.map { loadingOlderCodeThreadIds.contains($0) } ?? false
    }
    public var isCompactingCodeThread = false
    public var codeApprovalRules: [CodeApprovalRule] = []

    // Git, PR, CI, Review & Inspector state
    public var codeGitStatusByProject: [String: CodeGitStatus] = [:]
    public var codeGitStatusByThread: [String: CodeGitStatus] = [:]
    var codeGitStatusBySibling: [String: CodeGitStatus] = [:]
    var codeGitDiffGeneration: [String: UUID] = [:]
    var codeGitFileDiffFailures: Set<String> = []
    var codeGitPendingMutations: [String: UUID] = [:]
    public var codeGitFileDiffs: [String: CodeGitFileDiff] = [:]
    public var isLoadingCodeGit = false
    @ObservationIgnored var codeGitLoadCount = 0
    var codeGitBranchDiffs: [CodeGitHistoryScope: CodeGitBranchDiff] = [:]
    public var codeGitPRByProject: [String: CodeGitPRStatusResponse] = [:]
    public var codeGitPRByThread: [String: CodeGitPRStatusResponse] = [:]
    public var codeGitPRDetailsByProject: [String: CodeGitPRDetails] = [:]
    var codeGitPRRevision: [CodeGitHistoryScope: UUID] = [:]
    var codeGitCommitLogs: [CodeGitHistoryScope: [CodeGitCommitEntry]] = [:]
    public var codeGitCommitDiffByKey: [String: CodeGitCommitDiff] = [:]
    public var codeReviewResultByProject: [String: CodeReviewResponse] = [:]
    public var codeGitStashesByProject: [String: [CodeGitStashEntry]] = [:]
    public var isBusyCodeGitOp = false
    public var isLoadingCodePRDetails = false
    public var isRunningCodeReview = false

    // Local CLI session discovery & import
    public var codeCLISessions: [CodeCLISessionSummary] = []
    public var isLoadingCodeCLISessions = false
    public var isCLISessionImportSheetPresented = false

    // Built-in Web Preview & multi-session preview pool state
    public var codePreviewURLByProject: [String: String] = [:]
    public var codeDetectedPreviewURLByProject: [String: String] = [:]
    public var codePreviewConsoleByProject: [String: [CodePreviewConsoleEntry]] = [:]
    public var codePreviewConsoleByScope: [String: [CodePreviewConsoleEntry]] = [:]
    public var codePreviewDevServerSessionByProject: [String: String] = [:]
    public var codePreviewPresetsByScope: [String: [CodePreviewPreset]] = [:]
    public var codePreviewDefaultPresetByScope: [String: String] = [:]
    public var codePreviewActiveSession: CodePreviewSession? = nil
    public var codePreviewSessions: [CodePreviewSession] = []
    public var codePreviewLiveDevCount = 0
    public var codePreviewMaxLiveSlots = 3
    public var codePreviewTotalRssBytes: Int64 = 0
    public var codePreviewSelectedPresetByProject: [String: String] = [:]
    public var codePreviewSelectedModeByProject: [String: CodePreviewMode] = [:]
    public var codePreviewStartingScopes: Set<String> = []
    public var isStartingCodePreview: Bool { !codePreviewStartingScopes.isEmpty }
    public var detachedCodePreviewTabIds: Set<String> = []
    public var detachedCodePreviewTargetsByTabId: [String: CodePreviewWindowTarget] = [:]
    @ObservationIgnored var codePreviewPollTasksByScope: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var codePreviewHeartbeatTask: Task<Void, Never>? = nil

    // Workspace file tree
    public var codeWorkspaceTreeByKey: [String: [CodeWorkspaceTreeEntry]] = [:]
    public internal(set) var codeWorkspaceTreeLoadingKeys: Set<String> = []
    public internal(set) var codeWorkspaceTreeErrorByKey: [String: String] = [:]
    public var isLoadingCodeTree = false

    // Multi-tab & split-pane interactive PTY terminal (backed by per-session CodeTerminalBox)
    public var codeTerminalSessions: [String: CodeTerminalSession] = [:]
    public var codeTerminalOutputs: [String: String] {
        get {
            var map: [String: String] = [:]
            map.reserveCapacity(codeTerminalBoxes.count)
            for (key, box) in codeTerminalBoxes {
                map[key] = box.output
            }
            return map
        }
        set {
            for (key, text) in newValue {
                let box = codeTerminalBox(for: key)
                if !box.output.isByteEqual(to: text) { box.output = text }
            }
            for (key, box) in codeTerminalBoxes where newValue[key] == nil {
                if !box.output.isEmpty { box.output = "" }
            }
        }
    }
    @ObservationIgnored var codeTerminalScreens: [String: TerminalScreen] = [:]
    @ObservationIgnored var codeTerminalStreamTasks: [String: Task<Void, Never>] = [:]
    public var codeTerminalSplitKeyByPrimary: [String: String] = [:]
    public var codeTerminalStyledLines: [String: [TerminalStyledLine]] {
        get {
            var map: [String: [TerminalStyledLine]] = [:]
            map.reserveCapacity(codeTerminalBoxes.count)
            for (key, box) in codeTerminalBoxes {
                map[key] = box.styledLines
            }
            return map
        }
        set {
            for (key, lines) in newValue {
                codeTerminalBox(for: key).styledLines = lines
            }
            for (key, box) in codeTerminalBoxes where newValue[key] == nil {
                if !box.styledLines.isEmpty { box.styledLines = [] }
            }
        }
    }
    public internal(set) var codeTerminalRevisionByKey: [String: Int] {
        get {
            var map: [String: Int] = [:]
            map.reserveCapacity(codeTerminalBoxes.count)
            for (key, box) in codeTerminalBoxes {
                map[key] = box.revision
            }
            return map
        }
        set {
            for (key, rev) in newValue {
                let box = codeTerminalBox(for: key)
                if box.revision != rev { box.revision = rev }
            }
            for (key, box) in codeTerminalBoxes where newValue[key] == nil {
                if box.revision != 0 { box.revision = 0 }
            }
        }
    }
    public var codeTerminalCursorByKey: [String: CodeTerminalCursorState] {
        get {
            var map: [String: CodeTerminalCursorState] = [:]
            map.reserveCapacity(codeTerminalBoxes.count)
            for (key, box) in codeTerminalBoxes {
                if let cursor = box.cursor {
                    map[key] = cursor
                }
            }
            return map
        }
        set {
            for (key, cursor) in newValue {
                let box = codeTerminalBox(for: key)
                if box.cursor != cursor { box.cursor = cursor }
            }
            for (key, box) in codeTerminalBoxes where newValue[key] == nil {
                if box.cursor != nil { box.cursor = nil }
            }
        }
    }
    public var codeTerminalMouseModeByKey: [String: TerminalMouseMode] {
        get {
            var map: [String: TerminalMouseMode] = [:]
            map.reserveCapacity(codeTerminalBoxes.count)
            for (key, box) in codeTerminalBoxes {
                map[key] = box.mouseMode
            }
            return map
        }
        set {
            for (key, mode) in newValue {
                let box = codeTerminalBox(for: key)
                if box.mouseMode != mode { box.mouseMode = mode }
            }
            for (key, box) in codeTerminalBoxes where newValue[key] == nil {
                if box.mouseMode != .none { box.mouseMode = .none }
            }
        }
    }
    public var codeTerminalSGRMouseByKey: [String: Bool] {
        get {
            var map: [String: Bool] = [:]
            map.reserveCapacity(codeTerminalBoxes.count)
            for (key, box) in codeTerminalBoxes {
                map[key] = box.sgrMouse
            }
            return map
        }
        set {
            for (key, sgr) in newValue {
                let box = codeTerminalBox(for: key)
                if box.sgrMouse != sgr { box.sgrMouse = sgr }
            }
            for (key, box) in codeTerminalBoxes where newValue[key] == nil {
                if box.sgrMouse != false { box.sgrMouse = false }
            }
        }
    }
    @ObservationIgnored var codeTerminalPublishTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var codeTerminalLastPublishAt: [String: Date] = [:]
    @ObservationIgnored var codeTerminalLinksCache: [String: (revision: Int, links: [TerminalLinkMatch])] = [:]
    @ObservationIgnored var codeTerminalSearchCache: [String: (revision: Int, query: String, caseSensitive: Bool, matches: [TerminalSearchMatch])] = [:]

    // Composer history & drafts
    public var codePromptHistory: [String] = [] {
        didSet {
            UserDefaults.standard.set(Array(codePromptHistory.prefix(100)), forKey: Self.savedCodePromptHistoryKey)
        }
    }
    public var codeDraftRevisionByThread: [String: Int] = [:]

    // Skills, Harness config, Local Memory, Project config & Daemon health
    public var codeSkills: [CodeSkillItem] = []
    public var accountSkills: [CodeSkillItem] = []
    public var isLoadingAccountSkills = false
    public var togglingSkillAutoInvokeSlugs: Set<String> = []
    public var codeHarnessConfig: CodeHarnessConfig? = nil
    public var isLoadingCodeHarnessConfig = false
    public var codeMemoryConfig: CodeMemoryConfig? = nil
    public var codeMemoryStatus: CodeMemoryStatus? = nil
    public var codeMemoryItems: [CodeMemoryItem] = []
    public var codeMemorySummaries: CodeMemorySummaries? = nil
    public var codeMemoryRollouts: [CodeMemoryRollout] = []
    public var codeMemoryRuns: [CodeMemoryRun] = []
    public var codeMemorySnapshots: [CodeMemorySnapshot] = []
    public var isLoadingCodeMemory = false
    public var isConsolidatingCodeMemory = false
    public var codeMemoryPendingForgetQuery: String? = nil
    public var codeMemoryPendingForgetCandidates: [CodeMemoryItem] = []
    public var codeProjectScriptsByProject: [String: [CodeProjectScript]] = [:]
    public var codeProjectConfigByProject: [String: CodeProjectConfig] = [:]
    public var isCleaningCodeWorktrees = false
    public var localBridgeHealth: CodeDaemonHealth? = nil
    @ObservationIgnored var hasSyncedBundledBridgeThisLaunch = false
    @ObservationIgnored var pendingBundledBridgeUpgrade = false
    @ObservationIgnored var isSyncingBundledBridge = false

    // Custom providers, per-provider execution harness & API keys
    public var customProviders: [CustomProvider] = []
    public var customProviderPresets: [CustomProviderPreset] = []
    public var isLoadingCustomProviders = false
    public var providerHarnesses: [String: String] = ["claude": "morphcode", "codex": "morphcode", "agy": "native"]
    public var orchestratorModel: String = "claude/claude-sonnet-5-5"
    public var workerDefaultModel: String = ""
    public var workerEffort: String = ""
    public var workerHarnesses: [String: String] = ["claude": "morphcode", "codex": "morphcode", "agy": "native"]
    public var nativeCliAvailable: [String: Bool] = [:]
    public var nativeCliInstallStatus: [String: NativeCLIInstallStatus] = [:]
    public var providerKeyStatus: [String: Bool] = [:]
    public var providerBaseURLs: [String: String] = [:]
    public var isSavingProviderHarnesses = false
    @ObservationIgnored var hasStartedNativeCLIAutoInstall = false
    @ObservationIgnored var nativeCLIInstallTasks: [NativeCLITool: Task<Void, Never>] = [:]

    // Archive, project ordering, appearances, triage & search
    public var isCodeArchivePresented = false
    public var codeProjectOrder: [String] = [] {
        didSet {
            UserDefaults.standard.set(codeProjectOrder, forKey: Self.savedCodeProjectOrderKey)
            rebuildCodeFolderProjects()
        }
    }
    public var collapsedCodeProjectIds: Set<String> = [] {
        didSet {
            UserDefaults.standard.set(Array(collapsedCodeProjectIds).sorted(), forKey: Self.savedCollapsedCodeProjectsKey)
        }
    }
    public var codeProjectAppearances: [String: CodeProjectAppearance] = [:] {
        didSet {
            if let data = CodeProjectAppearance.encodeStore(codeProjectAppearances) {
                UserDefaults.standard.set(data, forKey: Self.savedCodeProjectAppearancesKey)
            }
        }
    }
    public internal(set) var stickyTriageThreadId: String? = nil
    public internal(set) var stickyTriageStatus: CodeThreadVisualStatus? = nil
    @ObservationIgnored var snoozeWakeupTask: Task<Void, Never>? = nil
    public internal(set) var snoozeClockTick: Int = 0
    public var codeSearchHits: [CodeSearchHit] = []

    // Per-thread right panel store & ephemeral content
    @ObservationIgnored var codeInspectorStore = CodeInspectorThreadStore()
    @ObservationIgnored var isApplyingCodeInspectorState = false
    @ObservationIgnored var codeInspectorPersistTask: Task<Void, Never>?
    @ObservationIgnored var codeBrowserModels: [String: MorphWebPreviewModel] = [:]
    @ObservationIgnored var codeInspectorFileContent: [String: CodeInspectorFileContent] = [:]
    @ObservationIgnored var codeInspectorFileContentOrder: [String] = []
    @ObservationIgnored private var layoutWidthPersistTask: Task<Void, Never>?

    // Layout & Notification preferences
    public var codeSidebarWidth: CGFloat = 272 {
        didSet {
            let clamped = min(420, max(220, codeSidebarWidth))
            if clamped != codeSidebarWidth { codeSidebarWidth = clamped; return }
            schedulePersistLayoutWidths()
        }
    }
    public var codeInspectorWidth: CGFloat = 380 {
        didSet {
            if !codeInspectorWidth.isFinite || codeInspectorWidth < MorphMacWindowLayout.minInspectorWidth {
                codeInspectorWidth = MorphMacWindowLayout.minInspectorWidth
            }
            schedulePersistLayoutWidths()
        }
    }

    private func schedulePersistLayoutWidths() {
        layoutWidthPersistTask?.cancel()
        layoutWidthPersistTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            UserDefaults.standard.set(Double(self.codeSidebarWidth), forKey: Self.savedCodeSidebarWidthKey)
            UserDefaults.standard.set(Double(self.codeInspectorWidth), forKey: Self.savedCodeInspectorWidthKey)
            self.layoutWidthPersistTask = nil
        }
    }

    public var codeNotificationsEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(codeNotificationsEnabled, forKey: Self.savedCodeNotificationsKey)
            recomputeCodeNotifiedAttentionCount()
        }
    }
    public var codeNotifyTurnDone: Bool = true {
        didSet {
            UserDefaults.standard.set(codeNotifyTurnDone, forKey: Self.savedCodeNotifyTurnDoneKey)
            recomputeCodeNotifiedAttentionCount()
        }
    }
    public var codeNotifyTurnFailed: Bool = true {
        didSet {
            UserDefaults.standard.set(codeNotifyTurnFailed, forKey: Self.savedCodeNotifyTurnFailedKey)
            recomputeCodeNotifiedAttentionCount()
        }
    }
    public var codeNotifyAttention: Bool = true {
        didSet {
            UserDefaults.standard.set(codeNotifyAttention, forKey: Self.savedCodeNotifyAttentionKey)
            recomputeCodeNotifiedAttentionCount()
        }
    }
    public var codeNotificationSoundEnabled: Bool = true {
        didSet { UserDefaults.standard.set(codeNotificationSoundEnabled, forKey: Self.savedCodeNotificationSoundKey) }
    }
    @ObservationIgnored public var codeOnNotificationEvent: ((CodeNotificationEvent) -> Void)? = nil

    // Dialogs & composer settings
    public var codeThreadPendingRename: CodeThread?
    public var codeThreadPendingDelete: CodeThread?
    public var codeThreadPendingDelegate: CodeThread?
    public internal(set) var codeComposerProcessingImages = 0
    public var codeFollowUpMode: CodeFollowUpMode = .steer {
        didSet { UserDefaults.standard.set(codeFollowUpMode.rawValue, forKey: Self.savedCodeFollowUpModeKey) }
    }
    public var codeTitleStyle: CodeTitleStyle = .summary {
        didSet { UserDefaults.standard.set(codeTitleStyle.rawValue, forKey: Self.savedCodeTitleStyleKey) }
    }
    public var codeTitleFormat: String = MorphAppState.defaultCodeTitleFormat {
        didSet { UserDefaults.standard.set(codeTitleFormat, forKey: Self.savedCodeTitleFormatKey) }
    }
    public internal(set) var codeTitleAutoRefresh: Bool = true {
        didSet { UserDefaults.standard.set(codeTitleAutoRefresh, forKey: Self.savedCodeTitleAutoRefreshKey) }
    }
    @ObservationIgnored var codeTitleAutoRefreshUnsaved = false
    @ObservationIgnored var codeTitleAutoRefreshPushedToLocal: Bool?
    @ObservationIgnored var codeTitleAutoRefreshSyncTask: Task<Void, Never>?

    @discardableResult
    public func updateCodeTitleFormat(_ rawFormat: String, notify: Bool = false) -> Bool {
        guard let normalized = CodeTitleFormatPolicy.normalized(rawFormat) else { return false }
        let changed = normalized != codeTitleFormat
        if changed {
            codeTitleFormat = normalized
        }
        if notify {
            showInfo(L("Saved title format."))
        }
        return changed
    }

    public var codeLastNewThreadMode: CodeNewThreadMode? = nil {
        didSet {
            if let codeLastNewThreadMode {
                UserDefaults.standard.set(codeLastNewThreadMode.rawValue, forKey: Self.savedCodeLastNewThreadModeKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.savedCodeLastNewThreadModeKey)
            }
        }
    }
    public var codeDefaultAccessMode: CodeAccessMode = .newThreadDefault {
        didSet {
            UserDefaults.standard.set(codeDefaultAccessMode.rawValue, forKey: Self.savedCodeDefaultAccessModeKey)
            if selectedCodeThreadId == nil {
                selectedCodeAccessMode = codeDefaultAccessMode
            }
        }
    }
    public static let defaultCodeTitleFormat = L("[TEAM #] Brief summary")

    // Live streaming runs & offline outbox
    public internal(set) var codeLiveRuns: [String: CodeLiveRun] = [:] {
        didSet {
            let visibleIds = activeVisibleCodeRunThreadIds
            for (tid, run) in codeLiveRuns {
                run.setVisible(visibleIds.contains(tid))
                if run.onMascotStateChanged == nil {
                    run.onMascotStateChanged = { [weak self] in
                        self?.recomputeCodeMenuBarMascotState()
                    }
                }
            }
            for (tid, box) in codeThreadBoxes {
                let next = codeLiveRuns[tid]
                if box.liveRun !== next {
                    box.liveRun = next
                }
            }
            recomputeCodeMenuBarMascotState()
            if !codeThreadBoxes.isEmpty {
                let changedIds = Set(oldValue.keys).symmetricDifference(codeLiveRuns.keys)
                for tid in changedIds {
                    if let parentId = codeThreadsById[tid]?.parentThreadId,
                       let parentBox = codeThreadBoxes[parentId] {
                        let nextHasOverview = computeHasCodeOverviewContent(for: parentId)
                        if parentBox.hasOverviewContent != nextHasOverview {
                            parentBox.hasOverviewContent = nextHasOverview
                        }
                    }
                }
            }
        }
    }
    public internal(set) var switchingCodeModelThreadIds: Set<String> = []
    public internal(set) var codePendingOutboxByThread: [String: [CodePendingOutboxItem]] = [:]
    @ObservationIgnored let codeOutboxRuntime = CodeOutboxRuntime()
    public internal(set) var pendingDraftCodeRun: CodeLiveRun? {
        didSet {
            if let draftRun = pendingDraftCodeRun, draftRun.onMascotStateChanged == nil {
                draftRun.onMascotStateChanged = { [weak self] in
                    self?.recomputeCodeMenuBarMascotState()
                }
            }
            recomputeCodeMenuBarMascotState()
        }
    }
    @ObservationIgnored var codeStreamTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored public var isCodeThreadOnScreen = true
    @ObservationIgnored var keptUnreadThreadId: String?
    public var codeTurnErrorBanner: (threadId: String, message: String)?
    public internal(set) var codeFileSearchResults: [String] = []
    @ObservationIgnored var codeFileCache: [String: Data] = [:]
    @ObservationIgnored var codeFileCacheOrder: [String] = []

    public var codeComposerDefaults: CodeComposerDefaults = .init()
    @ObservationIgnored var codeComposerDefaultsSyncTask: Task<Void, Never>?
    public var selectedCodeModel: String = CodeComposerDefaults.fallbackModel
    public var selectedCodeTarget: CodeExecutionTarget = .local
    public var selectedCodeAccessMode: CodeAccessMode = .newThreadDefault
    public var selectedCodeEffort: CodeReasoningEffort = .medium
    public var isCodeInspectorPresented = false {
        didSet {
            guard oldValue != isCodeInspectorPresented else { return }
            recordCodeInspectorState()
            syncCodeLiveRunVisibility()
        }
    }
    public var codeInspectorTabs = CodeInspectorTabList() {
        didSet {
            guard oldValue != codeInspectorTabs else { return }
            recordCodeInspectorState()
            syncCodeLiveRunVisibility()
        }
    }
    public var codeInspectorLayout: CodeInspectorLayout = .split
    public var isCodeFileSearchPresented = false
    public var codeInspectorFileTreeRequest = 0
    public var codeDestination: CodeDestination = .threads
    public var selectedCodeScheduleId: String?
    var codeThreadBeforeScheduled: String?
    var inlineReviewScheduledThreadId: String?
    public var codeScheduleDraft: CodeScheduleDraft?
    public var selectedCodeWorkflowId: String?
    public var codeWorkflowDraft: CodeWorkflowDraft?
    public var codeSmartSnoozeThread: CodeThread?
    public var isPickingCodeFolder = false
    public internal(set) var pendingUndo: MorphUndoOffer?
    public internal(set) var composerFocusRequest = 0

    // Connection, Notices & Runtime Tracking
    public var notice: MorphNotice?
    public internal(set) var serverURLString: String
    public internal(set) var memberId: String = "local"

    let store: LocalStore
    var syncEngine: SyncEngine
    public internal(set) var isRefreshingCodeQuotas: Bool = false
    @ObservationIgnored var loginSessionTransports: [String: any MorphTransport] = [:]
    @ObservationIgnored var voiceSessionCache = VoiceTranscriptionSessionCache()
    @ObservationIgnored var voiceSessionFetchTask: Task<VoiceTranscriptionSession, Error>?
    @ObservationIgnored var isShowingCodeAttentionInDock = false
    @ObservationIgnored var lastAppliedDockBadgeLabel: String? = nil

    @ObservationIgnored var customProvidersLoadSeq: UInt64 = 0
    @ObservationIgnored var providerHarnessesLoadSeq: UInt64 = 0
    @ObservationIgnored var providerHarnessesSavingCount = 0
    @ObservationIgnored var codeStreamTaskGeneration: [String: UInt64] = [:]
    @ObservationIgnored var codeLiveRunIsLocal: [String: Bool] = [:]
    @ObservationIgnored var localRefreshNeedsHydrateSelected = false
    @ObservationIgnored var codeMessageMutationSeq: [String: UInt64] = [:]
    @ObservationIgnored var pendingReadThreadCounts: [String: Int] = [:]
    @ObservationIgnored var pendingReadCompletedAt: [String: (seq: UInt64, date: Date)] = [:]
    @ObservationIgnored var pendingReadEpoch: [String: UInt64] = [:]
    @ObservationIgnored var pendingReviewDismissThreadCounts: [String: Int] = [:]
    @ObservationIgnored var pendingReviewDismissCompletedAt: [String: (seq: UInt64, date: Date)] = [:]
    @ObservationIgnored var pendingReviewDismissEpoch: [String: UInt64] = [:]
    @ObservationIgnored var pendingDeletedCodeThreadIds: Set<String> = []
    @ObservationIgnored var pendingDeletedInFlightIds: Set<String> = []
    @ObservationIgnored var pendingArchiveInFlightIds: Set<String> = []
    @ObservationIgnored var pendingDeletedCompletedAt: [String: (isLocal: Bool, seq: UInt64, date: Date)] = [:]
    @ObservationIgnored var pendingThreadFieldOverlays: [String: CodeThreadPendingOverlay] = [:]
    @ObservationIgnored var pendingThreadOverlayRev: UInt64 = 0
    @ObservationIgnored var pendingDecidedApprovalIds: Set<String> = []
    @ObservationIgnored var pendingDecidedApprovalInFlightIds: Set<String> = []
    @ObservationIgnored var pendingDecidedApprovalCompletedAt: [String: (isLocal: Bool, seq: UInt64, date: Date)] = [:]
    @ObservationIgnored var codeWorkspaceSnapshotSeq: UInt64 = 0
    @ObservationIgnored var lastAppliedLocalSnapshotStartSeq: UInt64 = 0
    @ObservationIgnored var codeFileCacheBytes: Int = 0
    @ObservationIgnored var codeTreeLoadingCounts: [String: Int] = [:]
    @ObservationIgnored var codeTreeLoadSeq: [String: UInt64] = [:]
    @ObservationIgnored var codeGitStatusSeq: [String: UUID] = [:]
    @ObservationIgnored var codeGitFileDiffRequests: [String: UUID] = [:]
    @ObservationIgnored var codeGitPRSeq: [String: UInt64] = [:]
    @ObservationIgnored var codeGitBranchDiffRequests: [String: UUID] = [:]
    var codeGitCommitLogRequests: [CodeGitHistoryScope: UUID] = [:]
    @ObservationIgnored var codeSwarmLoadSeq: [String: UInt64] = [:]
    @ObservationIgnored var codeFullTextSearchSeq: UInt64 = 0
    @ObservationIgnored var codeFullTextSearchTask: Task<Void, Never>?
    static let storageLog = Logger(subsystem: "ai.anymorph.morphcode", category: "storage")

    public static let defaultDaemonURL = URL(string: "http://\(MacBridgeAgent.activeListenAddress)")!
    public static let minimumSupportedDaemonVersion = "0.3.0"
    static let savedThemeModeKey = "ai.anymorph.morphcode.themeMode"
    static let savedCodeFollowUpModeKey = "ai.anymorph.morphcode.codeFollowUpMode"
    static let savedCodeTitleStyleKey = "ai.anymorph.morphcode.codeTitleStyle"
    static let savedCodeTitleFormatKey = "ai.anymorph.morphcode.codeTitleFormat"
    static let savedCodeTitleAutoRefreshKey = "ai.anymorph.morphcode.codeTitleAutoRefresh"
    static let savedCodeDefaultAccessModeKey = "ai.anymorph.morphcode.codeDefaultAccessMode"
    static let savedCodeLastNewThreadModeKey = "ai.anymorph.morphcode.codeLastNewThreadMode"
    static let savedCodeSidebarWidthKey = "ai.anymorph.morphcode.codeSidebarWidth"
    static let savedCodeInspectorWidthKey = "ai.anymorph.morphcode.codeInspectorWidth"
    static let savedCodeInspectorThreadStatesKey = "ai.anymorph.morphcode.codeInspectorThreadStates"
    static let savedCodeNotificationsKey = "ai.anymorph.morphcode.codeNotificationsEnabled"
    static let savedCodeNotifyTurnDoneKey = "ai.anymorph.morphcode.codeNotifyTurnDone"
    static let savedCodeNotifyTurnFailedKey = "ai.anymorph.morphcode.codeNotifyTurnFailed"
    static let savedCodeNotifyAttentionKey = "ai.anymorph.morphcode.codeNotifyAttention"
    static let savedCodeNotificationSoundKey = "ai.anymorph.morphcode.codeNotificationSoundEnabled"
    static let savedCodePromptHistoryKey = "ai.anymorph.morphcode.codePromptHistory"
    static let savedCodeProjectOrderKey = "ai.anymorph.morphcode.codeProjectOrder"
    static let savedCollapsedCodeProjectsKey = "ai.anymorph.morphcode.collapsedCodeProjects"
    static let savedCodeProjectAppearancesKey = "ai.anymorph.morphcode.codeProjectAppearances"

    public init(daemonURL: URL? = nil) {
        let environment = ProcessInfo.processInfo.environment
        let resolvedURL = daemonURL
            ?? environment["MORPHCODE_DAEMON_URL"].flatMap(URL.init(string:))
            ?? Self.defaultDaemonURL
        self.serverURLString = resolvedURL.absoluteString

        self.themeMode = Self.savedThemeMode
        if let savedFollowUp = UserDefaults.standard.string(forKey: Self.savedCodeFollowUpModeKey),
           let parsedFollowUp = CodeFollowUpMode(rawValue: savedFollowUp) {
            self.codeFollowUpMode = parsedFollowUp
        }
        if let savedTitleStyle = UserDefaults.standard.string(forKey: Self.savedCodeTitleStyleKey),
           let parsedTitleStyle = CodeTitleStyle(rawValue: savedTitleStyle) {
            self.codeTitleStyle = parsedTitleStyle
        }
        if let savedTitleFormat = UserDefaults.standard.string(forKey: Self.savedCodeTitleFormatKey),
           !savedTitleFormat.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.codeTitleFormat = savedTitleFormat
        }
        if let savedTitleAutoRefresh = UserDefaults.standard.object(forKey: Self.savedCodeTitleAutoRefreshKey) as? Bool {
            self.codeTitleAutoRefresh = savedTitleAutoRefresh
        }
        if let savedNewThreadMode = UserDefaults.standard.string(forKey: Self.savedCodeLastNewThreadModeKey),
           let parsedNewThreadMode = CodeNewThreadMode(rawValue: savedNewThreadMode) {
            self.codeLastNewThreadMode = parsedNewThreadMode
        }
        if let savedAccessMode = UserDefaults.standard.string(forKey: Self.savedCodeDefaultAccessModeKey),
           let parsedAccessMode = CodeAccessMode(rawValue: savedAccessMode) {
            self.codeDefaultAccessMode = parsedAccessMode
            self.selectedCodeAccessMode = parsedAccessMode
        }
        let savedComposerDefaults = CodeComposerDefaults.load()
        self.codeComposerDefaults = savedComposerDefaults
        self.selectedCodeModel = savedComposerDefaults.defaultModel
        self.selectedCodeEffort = savedComposerDefaults.preferredEffort(
            for: savedComposerDefaults.defaultModel,
            in: CodeModelOption.catalog
        )
        let savedSidebarW = UserDefaults.standard.double(forKey: Self.savedCodeSidebarWidthKey)
        if savedSidebarW >= 220 && savedSidebarW <= 420 {
            self.codeSidebarWidth = CGFloat(savedSidebarW)
        }
        let savedInspectorW = UserDefaults.standard.double(forKey: Self.savedCodeInspectorWidthKey)
        if savedInspectorW.isFinite && savedInspectorW >= MorphMacWindowLayout.minInspectorWidth {
            self.codeInspectorWidth = CGFloat(savedInspectorW)
        }
        if UserDefaults.standard.object(forKey: Self.savedCodeNotificationsKey) != nil {
            self.codeNotificationsEnabled = UserDefaults.standard.bool(forKey: Self.savedCodeNotificationsKey)
        }
        if UserDefaults.standard.object(forKey: Self.savedCodeNotifyTurnDoneKey) != nil {
            self.codeNotifyTurnDone = UserDefaults.standard.bool(forKey: Self.savedCodeNotifyTurnDoneKey)
        }
        if UserDefaults.standard.object(forKey: Self.savedCodeNotifyTurnFailedKey) != nil {
            self.codeNotifyTurnFailed = UserDefaults.standard.bool(forKey: Self.savedCodeNotifyTurnFailedKey)
        }
        if UserDefaults.standard.object(forKey: Self.savedCodeNotifyAttentionKey) != nil {
            self.codeNotifyAttention = UserDefaults.standard.bool(forKey: Self.savedCodeNotifyAttentionKey)
        }
        if UserDefaults.standard.object(forKey: Self.savedCodeNotificationSoundKey) != nil {
            self.codeNotificationSoundEnabled = UserDefaults.standard.bool(forKey: Self.savedCodeNotificationSoundKey)
        }
        if let savedHistory = UserDefaults.standard.stringArray(forKey: Self.savedCodePromptHistoryKey) {
            self.codePromptHistory = savedHistory
        }
        if let savedOrder = UserDefaults.standard.stringArray(forKey: Self.savedCodeProjectOrderKey) {
            self.codeProjectOrder = savedOrder
        }
        if let savedCollapsed = UserDefaults.standard.stringArray(forKey: Self.savedCollapsedCodeProjectsKey) {
            self.collapsedCodeProjectIds = Set(savedCollapsed)
        }
        if let savedAppearances = UserDefaults.standard.data(forKey: Self.savedCodeProjectAppearancesKey) {
            self.codeProjectAppearances = CodeProjectAppearance.decodeStore(savedAppearances)
        }

        let dbPath = Self.defaultDatabasePath()
        let openedStore: LocalStore
        do {
            openedStore = try LocalStore(path: dbPath)
        } catch {
            Self.storageLog.error("Failed to open SQLite store at \(dbPath, privacy: .public): \(error.localizedDescription, privacy: .public); falling back to :memory:")
            openedStore = try! LocalStore(path: ":memory:")
        }
        self.store = openedStore
        let daemonTransport = URLSessionMorphTransport(
            baseURL: resolvedURL,
            token: nil,
            memberId: "local",
            session: Self.codeRPCSession,
            streamSession: Self.codeStreamSession
        )
        self.syncEngine = SyncEngine(store: openedStore, transport: daemonTransport)

        if let cachedMac = try? openedStore.cachedMacCodeState() {
            self.localCodeState = cachedMac
        }
        rebuildCodeCaches()
        if let cachedDefaults = localCodeState?.composerDefaults {
            if codeComposerDefaults.merge(remote: cachedDefaults, preferRemote: false) {
                codeComposerDefaults.save()
                selectedCodeModel = codeComposerDefaults.defaultModel
                selectedCodeEffort = codeComposerDefaults.preferredEffort(
                    for: codeComposerDefaults.defaultModel,
                    in: availableCodeModels
                )
            }
        }
        if !Self.isCodeInspectorPersistenceDisabled {
            self.codeInspectorStore = CodeInspectorThreadStore.decodedFromPersistence(
                UserDefaults.standard.data(forKey: Self.savedCodeInspectorThreadStatesKey)
            )
        }
        // Start with no thread open so cold launch never marks an unread thread read; threads hydrate on demand when selected.
        self.selectedCodeThreadId = nil
        self.applyCodeInspectorState(forThreadId: nil)
        let persistedDrafts = (try? openedStore.loadAllCodeDrafts()) ?? [:]
        let persistedQuotes = (try? openedStore.loadAllCodeDraftQuotes()) ?? [:]
        if !persistedDrafts.isEmpty || !persistedQuotes.isEmpty {
            for key in Set(persistedDrafts.keys).union(persistedQuotes.keys) {
                let draft = CodeComposerDraft(text: persistedDrafts[key] ?? "", quotes: persistedQuotes[key] ?? [])
                if !draft.isEmpty {
                    self.codeDraftsByKey[key] = draft
                }
            }
            self.restoreCurrentCodeDraft()
        }
        scheduleLocalSQLiteMessagePrewarm()
        scheduleCodeCacheMaintenanceIfNeeded()
    }

    public var appVersionDisplay: String {
        let info = Bundle.main.infoDictionary
        let short = (info?["CFBundleShortVersionString"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "4.0.0"
        let build = (info?["CFBundleVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return build.isEmpty ? "v\(short)" : "v\(short) (\(build))"
    }

    // MARK: - Notices

    public func showInfo(_ text: String) {
        notice = MorphNotice(kind: .info, text: text)
    }

    /// Shows an info notice with a button, such as Undo, and returns its id.
    @discardableResult
    public func showInfo(_ text: String, action: MorphNotice.Action, duration: Double) -> UUID {
        let shown = MorphNotice(kind: .info, text: text, action: action, duration: duration)
        notice = shown
        return shown.id
    }

    public func showError(_ text: String) {
        notice = MorphNotice(kind: .error, text: text)
    }

    // MARK: - Storage

    static func defaultDatabasePath() -> String {
        if ProcessInfo.processInfo.environment["MORPH_EPHEMERAL_DB"] == "1" {
            return ":memory:"
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let isDevBundle = Bundle.main.bundleIdentifier?.lowercased().hasSuffix(".dev") ?? false
        let folderName = isDevBundle ? "MorphCode-Dev" : "MorphCode"
        let dir = base?.appendingPathComponent(folderName, isDirectory: true)
        if let dir {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.appendingPathComponent("morphcode-v4.sqlite3").path
        }
        return ":memory:"
    }
}

struct LocalBridgeUnavailable: LocalizedError {
    var errorDescription: String? {
        L("Unable to connect to the local morphcode daemon on %@.", MacBridgeAgent.activeListenAddress)
    }
}
