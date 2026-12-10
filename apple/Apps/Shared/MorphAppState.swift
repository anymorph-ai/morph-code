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
    public var isCommandPalettePresented = false
    public var isSettingsPresented = false
    public var settingsSection: MorphSettingsSection = .general
    public var isSidebarVisible = true
    public var themeMode: MorphThemeMode = .system {
        didSet {
            UserDefaults.standard.set(themeMode.rawValue, forKey: Self.savedThemeModeKey)
        }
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

    // Morph Code workspace state (projects, threads, streaming, approvals, schedules, providers)
    @ObservationIgnored var suppressCodeStateDiskCache = false
    public internal(set) var localCodeState: MorphCodeStateSnapshot? {
        didSet {
            rebuildCodeCaches()
            if !suppressCodeStateDiskCache, let localCodeState {
                store.cacheMacCodeStateAsync(localCodeState)
            }
        }
    }
    var localProjectIds: Set<String> = []
    var localThreadIds: Set<String> = []
    var localScheduleIds: Set<String> = []
    public internal(set) var codeProjects: [CodeProject] = []
    public internal(set) var codeThreads: [CodeThread] = []
    var visibleCodeThreads: [CodeThread] = []
    public internal(set) var listedCodeThreads: [CodeThread] = []
    public internal(set) var archivedCodeThreads: [CodeThread] = []
    public internal(set) var snoozedCodeThreads: [CodeThread] = []
    /// Each thread's side chats, newest first. They stay in `codeThreads` but out of every list, search and triage.
    public internal(set) var codeSideChatsByParent: [String: [CodeThread]] = [:]
    /// The side chat the Side Chat panel shows for each thread.
    public internal(set) var codeOpenSideChatByParent: [String: String] = [:]
    /// The side chat whose composer takes the focus as soon as it is on screen.
    public internal(set) var codeSideChatFocusRequest: String?
    public internal(set) var codeThreadUsage: [String: CodeTokenUsage] = [:]
    public internal(set) var localCodeDaemonVersion: String?
    public internal(set) var codeApprovals: [CodeApproval] = []
    public internal(set) var codeApprovalsByThread: [String: [CodeApproval]] = [:]
    public internal(set) var pendingCodeApprovalCountByThread: [String: Int] = [:]
    public internal(set) var pendingCodeQuestionsByThread: [String: [CodeUserQuestion]] = [:]
    public internal(set) var codeArtifacts: [CodeArtifact] = []
    public internal(set) var codeAccounts: [CodeAccountView] = []
    public internal(set) var codeSchedules: [CodeSchedule] = []
    var cachedLocalCodeModels: [CodeModelOption] = CodeModelOption.catalog
    @ObservationIgnored var codeMessageAccessOrder: [String] = []

    // Local morphcode daemon status
    public internal(set) var localBridgeOnline = false
    public internal(set) var isStartingLocalDaemon = false
    @ObservationIgnored var lastLocalBridgeVerifiedAt: Date?
    @ObservationIgnored var localBridgeStart: Task<Bool, Never>?
    @ObservationIgnored var localBridgeTask: Task<Void, Never>?
    @ObservationIgnored var hasSyncedBundledBridgeThisLaunch = false

    static let codeRPCSession = URLSessionMorphTransport.makeDedicatedSession(maxConnectionsPerHost: 24, timeoutIntervalForRequest: 30)
    static let codeStreamSession = URLSessionMorphTransport.makeDedicatedSession(maxConnectionsPerHost: 32, timeoutIntervalForRequest: 300)
    static let localBridgeHealthSession = URLSessionMorphTransport.makeDedicatedSession(maxConnectionsPerHost: 8, timeoutIntervalForRequest: 5)

    // Message hydration & workspace sync tracking
    @ObservationIgnored var codeMessageLoadSeq: [String: Int] = [:]
    @ObservationIgnored var codeMessageAppliedSeq: [String: Int] = [:]
    @ObservationIgnored var codeMessageLoadTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var localBridgePrefetchTask: Task<Void, Never>?
    @ObservationIgnored var sqliteMessagePrewarmTask: Task<Void, Never>?
    @ObservationIgnored var prewarmedCodeMessagesByThread: [String: [CodeMessage]] = [:]
    @ObservationIgnored var codeSyncedThreadUpdatedAt: [String: String] = [:]
    public internal(set) var codeLoadingMessageThreadIds: Set<String> = []
    public internal(set) var codeSyncedMessageThreadIds: Set<String> = []
    public internal(set) var codeMessageLoadErrorByThread: [String: String] = [:]
    @ObservationIgnored var localCodeWorkspaceSyncCount = 0
    public internal(set) var isSyncingLocalCodeWorkspace = false
    @ObservationIgnored var codeFileSearchTask: Task<Void, Never>?

    // Active selection & composer drafts
    public var selectedCodeThreadId: String?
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

    public var codeMessagesByThread: [String: [CodeMessage]] = [:] {
        didSet(oldValue) {
            var bumped: [String] = []
            for (tid, newMsgs) in codeMessagesByThread {
                if let oldMsgs = oldValue[tid], Self.messageArraysShareBuffer(oldMsgs, newMsgs) {
                    continue
                }
                bumped.append(tid)
            }
            for (tid, oldMsgs) in oldValue where codeMessagesByThread[tid] == nil && !oldMsgs.isEmpty {
                bumped.append(tid)
            }
            if !bumped.isEmpty {
                var next = codeMessagesRevisionByThread
                for tid in bumped {
                    next[tid, default: 0] &+= 1
                }
                codeMessagesRevisionByThread = next
            }
        }
    }
    public var codeComposerText = ""
    public var codeComposerAttachments: [CodeImageAttachment] = []
    public var codeDraftsByKey: [String: CodeComposerDraft] = [:]
    public var codeNewThreadBaseBranch: String? = nil
    public var isCodeThreadFindPresented = false
    public var codeThreadFindQuery = ""
    public var codeThreadHasMoreByThread: [String: Bool] = [:]
    public var codeThreadTotalCountByThread: [String: Int] = [:]
    public var isLoadingOlderCodeMessages = false
    public var isCompactingCodeThread = false
    public var codeApprovalRules: [CodeApprovalRule] = []

    // Git, PR, CI, Review & Inspector state
    public var codeGitStatusByProject: [String: CodeGitStatus] = [:]
    public var codeGitStatusByThread: [String: CodeGitStatus] = [:]
    public var codeGitFileDiffs: [String: CodeGitFileDiff] = [:]
    public var isLoadingCodeGit = false
    @ObservationIgnored var codeGitLoadCount = 0
    public var codeGitBranchDiffByProject: [String: CodeGitBranchDiff] = [:]
    public var codeGitPRByProject: [String: CodeGitPRStatusResponse] = [:]
    public var codeGitPRByThread: [String: CodeGitPRStatusResponse] = [:]
    public var codeGitPRDetailsByProject: [String: CodeGitPRDetails] = [:]
    public var codeGitCILogsByKey: [String: CodeGitCILogResponse] = [:]
    public var codeGitCommitLogByProject: [String: [CodeGitCommitEntry]] = [:]
    public var codeGitCommitDiffByKey: [String: CodeGitCommitDiff] = [:]
    public var codeReviewResultByProject: [String: CodeReviewResponse] = [:]
    public var codeGitStashesByProject: [String: [CodeGitStashEntry]] = [:]
    public var isBusyCodeGitOp = false
    public var isLoadingCodePRDetails = false
    public var isLoadingCodeCILogs = false
    public var isLoadingCodeCommitLog = false
    public var isRunningCodeReview = false

    // Local CLI session discovery & import
    public var codeCLISessions: [CodeCLISessionSummary] = []
    public var isLoadingCodeCLISessions = false
    public var isCLISessionImportSheetPresented = false

    // Built-in Web Preview state
    public var codePreviewURLByProject: [String: String] = [:]
    public var codeDetectedPreviewURLByProject: [String: String] = [:]
    public var codePreviewConsoleByProject: [String: [CodePreviewConsoleEntry]] = [:]
    public var codePreviewDevServerSessionByProject: [String: String] = [:]

    // Workspace file tree
    public var codeWorkspaceTreeByKey: [String: [CodeWorkspaceTreeEntry]] = [:]
    public internal(set) var codeWorkspaceTreeLoadingKeys: Set<String> = []
    public internal(set) var codeWorkspaceTreeErrorByKey: [String: String] = [:]
    public var isLoadingCodeTree = false

    // Multi-tab & split-pane interactive PTY terminal
    public var codeTerminalSessions: [String: CodeTerminalSession] = [:]
    public var codeTerminalOutputs: [String: String] = [:]
    @ObservationIgnored var codeTerminalScreens: [String: TerminalScreen] = [:]
    @ObservationIgnored var codeTerminalStreamTasks: [String: Task<Void, Never>] = [:]
    public var codeTerminalTabsByScope: [String: [CodeTerminalTab]] = [:]
    public var activeCodeTerminalTabByScope: [String: String] = [:]
    public var codeTerminalSplitKeyByPrimary: [String: String] = [:]
    public var codeTerminalStyledLines: [String: [TerminalStyledLine]] = [:]
    public var codeTerminalCursorByKey: [String: CodeTerminalCursorState] = [:]
    public var codeTerminalMouseModeByKey: [String: TerminalMouseMode] = [:]
    public var codeTerminalSGRMouseByKey: [String: Bool] = [:]

    // Composer history & drafts
    public var codePromptHistory: [String] = [] {
        didSet {
            UserDefaults.standard.set(Array(codePromptHistory.prefix(100)), forKey: Self.savedCodePromptHistoryKey)
        }
    }
    public var codeDraftRevisionByThread: [String: Int] = [:]

    // Skills, Harness config, Project scripts & Daemon health
    public var codeSkills: [CodeSkillItem] = []
    public var codeHarnessConfig: CodeHarnessConfig? = nil
    public var isLoadingCodeHarnessConfig = false
    public var codeProjectScriptsByProject: [String: [CodeProjectScript]] = [:]
    public var localBridgeHealth: CodeDaemonHealth? = nil

    // Custom providers & per-provider execution harness
    public var customProviders: [CustomProvider] = []
    public var customProviderPresets: [CustomProviderPreset] = []
    public var isLoadingCustomProviders = false
    public var providerHarnesses: [String: String] = ["claude": "morphcode", "codex": "morphcode"]
    public var orchestratorModel: String = "claude/claude-sonnet-5-5"
    public var workerDefaultModel: String = ""
    public var workerEffort: String = ""
    public var workerHarnesses: [String: String] = ["claude": "morphcode", "codex": "morphcode"]
    public var nativeCliAvailable: [String: Bool] = [:]
    public var providerKeyStatus: [String: Bool] = [:]
    public var providerBaseURLs: [String: String] = [:]
    public var isSavingProviderHarnesses = false

    // Archive, project ordering, triage & search
    public var isCodeArchivePresented = false
    public var codeProjectOrder: [String] = [] {
        didSet {
            UserDefaults.standard.set(codeProjectOrder, forKey: Self.savedCodeProjectOrderKey)
        }
    }
    public var collapsedCodeProjectIds: Set<String> = [] {
        didSet {
            UserDefaults.standard.set(Array(collapsedCodeProjectIds).sorted(), forKey: Self.savedCollapsedCodeProjectsKey)
        }
    }
    public internal(set) var stickyTriageThreadId: String? = nil
    public internal(set) var stickyTriageStatus: CodeThreadVisualStatus? = nil
    @ObservationIgnored var pendingReadThreadIds: Set<String> = []
    @ObservationIgnored var snoozeWakeupTask: Task<Void, Never>? = nil
    public internal(set) var snoozeClockTick: Int = 0
    public var codeSearchHits: [CodeSearchHit] = []
    public var codePendingFileViewer: CodeFileOpenRequest? = nil

    // Layout & Notification preferences
    public var codeSidebarWidth: CGFloat = 272 {
        didSet {
            let clamped = min(420, max(220, codeSidebarWidth))
            if clamped != codeSidebarWidth { codeSidebarWidth = clamped; return }
            UserDefaults.standard.set(Double(clamped), forKey: Self.savedCodeSidebarWidthKey)
        }
    }
    public var codeInspectorWidth: CGFloat = 380 {
        didSet {
            let clamped = min(760, max(320, codeInspectorWidth))
            if clamped != codeInspectorWidth { codeInspectorWidth = clamped; return }
            UserDefaults.standard.set(Double(clamped), forKey: Self.savedCodeInspectorWidthKey)
        }
    }
    public var codeNotificationsEnabled: Bool = true {
        didSet { UserDefaults.standard.set(codeNotificationsEnabled, forKey: Self.savedCodeNotificationsKey) }
    }
    public var codeNotifyTurnDone: Bool = true {
        didSet { UserDefaults.standard.set(codeNotifyTurnDone, forKey: Self.savedCodeNotifyTurnDoneKey) }
    }
    public var codeNotifyTurnFailed: Bool = true {
        didSet { UserDefaults.standard.set(codeNotifyTurnFailed, forKey: Self.savedCodeNotifyTurnFailedKey) }
    }
    public var codeNotifyAttention: Bool = true {
        didSet { UserDefaults.standard.set(codeNotifyAttention, forKey: Self.savedCodeNotifyAttentionKey) }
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
    public static let defaultCodeTitleFormat = "[TAG] Concise summary"

    // Live streaming runs
    public internal(set) var codeLiveRuns: [String: CodeLiveRun] = [:]
    public internal(set) var pendingDraftCodeRun: CodeLiveRun?
    var codeStreamTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored public var isCodeThreadOnScreen = true
    @ObservationIgnored var keptUnreadThreadId: String?
    public var codeTurnErrorBanner: (threadId: String, message: String)?
    public internal(set) var codeFileSearchResults: [String] = []
    var codeFileCache: [String: Data] = [:]
    var codeFileCacheOrder: [String] = []

    public var selectedCodeModel: String = "claude/claude-sonnet-5-5"
    public var selectedCodeTarget: CodeExecutionTarget = .local
    public var selectedCodeAccessMode: CodeAccessMode = .defaultPermissions
    public var selectedCodeEffort: CodeReasoningEffort = .medium
    public var isCodeInspectorPresented = false
    public var codeInspectorSection: CodeInspectorSection = .preview
    public var codeDestination: CodeDestination = .threads
    public var selectedCodeScheduleId: String?
    var codeThreadBeforeScheduled: String?
    public var codeScheduleDraft: CodeScheduleDraft?
    public internal(set) var composerFocusRequest = 0

    // Connection & Notices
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

    public static let defaultDaemonURL = URL(string: "http://\(MacBridgeAgent.listenAddress)")!
    public static let minimumSupportedDaemonVersion = "0.3.0"
    static let savedThemeModeKey = "ai.anymorph.morphcode.themeMode"
    static let savedCodeFollowUpModeKey = "ai.anymorph.morphcode.codeFollowUpMode"
    static let savedCodeTitleStyleKey = "ai.anymorph.morphcode.codeTitleStyle"
    static let savedCodeTitleFormatKey = "ai.anymorph.morphcode.codeTitleFormat"
    static let savedCodeSidebarWidthKey = "ai.anymorph.morphcode.codeSidebarWidth"
    static let savedCodeInspectorWidthKey = "ai.anymorph.morphcode.codeInspectorWidth"
    static let savedCodeNotificationsKey = "ai.anymorph.morphcode.codeNotificationsEnabled"
    static let savedCodeNotifyTurnDoneKey = "ai.anymorph.morphcode.codeNotifyTurnDone"
    static let savedCodeNotifyTurnFailedKey = "ai.anymorph.morphcode.codeNotifyTurnFailed"
    static let savedCodeNotifyAttentionKey = "ai.anymorph.morphcode.codeNotifyAttention"
    static let savedCodeNotificationSoundKey = "ai.anymorph.morphcode.codeNotificationSoundEnabled"
    static let savedCodePromptHistoryKey = "ai.anymorph.morphcode.codePromptHistory"
    static let savedCodeProjectOrderKey = "ai.anymorph.morphcode.codeProjectOrder"
    static let savedCollapsedCodeProjectsKey = "ai.anymorph.morphcode.collapsedCodeProjects"

    public init(daemonURL: URL? = nil) {
        let environment = ProcessInfo.processInfo.environment
        let resolvedURL = daemonURL
            ?? environment["MORPHCODE_DAEMON_URL"].flatMap(URL.init(string:))
            ?? Self.defaultDaemonURL
        self.serverURLString = resolvedURL.absoluteString

        if let savedTheme = UserDefaults.standard.string(forKey: Self.savedThemeModeKey),
           let parsedTheme = MorphThemeMode(rawValue: savedTheme) {
            self.themeMode = parsedTheme
        }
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
        let savedSidebarW = UserDefaults.standard.double(forKey: Self.savedCodeSidebarWidthKey)
        if savedSidebarW >= 220 && savedSidebarW <= 420 {
            self.codeSidebarWidth = CGFloat(savedSidebarW)
        }
        let savedInspectorW = UserDefaults.standard.double(forKey: Self.savedCodeInspectorWidthKey)
        if savedInspectorW >= 320 && savedInspectorW <= 760 {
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

        let dbPath = Self.defaultDatabasePath()
        let openedStore = (try? LocalStore(path: dbPath)) ?? (try! LocalStore(path: ":memory:"))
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
        let initialThread = defaultInitialCodeThread
        self.selectedCodeThreadId = initialThread?.id
        if let initialThread {
            adoptComposerSettings(of: initialThread)
        }
        if let firstId = selectedCodeThreadId,
           let msgs = try? openedStore.cachedCodeMessages(threadId: firstId),
           !msgs.isEmpty {
            self.codeMessagesByThread[firstId] = msgs
            self.codeMessagesRevisionByThread[firstId] = 1
        }
        if let persistedDrafts = try? openedStore.loadAllCodeDrafts() {
            for (key, text) in persistedDrafts where !text.isEmpty {
                self.codeDraftsByKey[key] = CodeComposerDraft(text: text)
            }
            self.restoreCurrentCodeDraft()
        }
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

    public func showError(_ text: String) {
        notice = MorphNotice(kind: .error, text: text)
    }

    // MARK: - Storage

    static func defaultDatabasePath() -> String {
        if ProcessInfo.processInfo.environment["MORPH_EPHEMERAL_DB"] == "1" {
            return ":memory:"
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let dir = base?.appendingPathComponent("MorphCode", isDirectory: true)
        if let dir {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.appendingPathComponent("morphcode-v4.sqlite3").path
        }
        return ":memory:"
    }
}

struct LocalBridgeUnavailable: LocalizedError {
    var errorDescription: String? {
        "Unable to connect to the local morphcode daemon on \(MacBridgeAgent.listenAddress)."
    }
}
