import SwiftUI
import UniformTypeIdentifiers
import WebKit
import MorphCore
import AppKit

extension Notification.Name {
    /// Posted by the `⌃⇧M` shortcut to toggle the model picker in the key window's active Morph Code workspace.
    static let morphOpenModelPickerRequested = Notification.Name("ai.anymorph.morph.openModelPickerRequested")
    /// Posted right after a macOS composer keyboard submit (`Return` / `⌘Return`) so the cursor-obscured state set
    /// by `NSTextView.keyDown` is cleared before the next SwiftUI `.onHover` check.
    static let morphCursorRevealAfterSubmit = Notification.Name("ai.anymorph.morph.cursorRevealAfterSubmit")
}

/// Synchronous payload for `.morphOpenModelPickerRequested` so callers can tell whether an active Morph Code
/// workspace actually handled the shortcut (avoiding swallowing the key in non-Code modes).
@MainActor
final class MorphModelPickerShortcutRequest {
    let window: NSWindow?
    init(window: NSWindow?) { self.window = window }
    var handled = false
}

/// Focused-scene context for the active Morph Code window (main window or secondary thread window), so macOS
/// menu shortcuts (`⌥⌘R`, `⌥⌘P`, `⌘⇧A`, `⌥⌘L`) always act on the key window's thread.
struct MorphFocusedCodeThreadContext {
    let thread: CodeThread?
    let isCodeModeActive: Bool
    let isSecondaryWindow: Bool
    let rename: (@MainActor () -> Void)?
}

private struct MorphFocusedCodeThreadContextKey: FocusedValueKey {
    typealias Value = MorphFocusedCodeThreadContext
}

extension FocusedValues {
    var morphCodeThreadContext: MorphFocusedCodeThreadContext? {
        get { self[MorphFocusedCodeThreadContextKey.self] }
        set { self[MorphFocusedCodeThreadContextKey.self] = newValue }
    }
}

/// Morph Code's main area: the open thread or 예약됨, as the sidebar picked.
/// Keeps both layers warm once visited so hopping to 예약됨 and back to a thread never recreates the workspace.
struct MorphCodeMainArea: View {
    @Bindable var state: MorphAppState
    var topInset: CGFloat = 0

    var body: some View {
        MorphKeepAliveStack(
            active: state.codeDestination,
            items: [CodeDestination.threads, .scheduled]
        ) { destination in
            switch destination {
            case .threads:
                MorphCodeMacDeckShell(state: state, topInset: topInset)
            case .scheduled:
                MorphCodeScheduledView(state: state, topInset: topInset)
            }
        }
    }
}

/// Codex-style workspace for Morph Code: each turn's work folds into short lines above its full Markdown answer,
/// a running turn shows what it is doing now, and cards carry images, documents, browser live views and approvals.
/// The composer takes `@file` mentions and images: pasted, dropped anywhere on the workspace, or picked from the +
/// menu, waiting as tiles inside the composer card until they go with the request.
public struct MorphCodeWorkspaceView: View {
    @Bindable var state: MorphAppState
    var topInset: CGFloat
    @State private var composerFocused = false
    @State private var isSwarmBoardExpanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.morphWindowVisibility) private var windowVisibility
    @Environment(\.morphTabPaneVisibility) private var tabPaneVisibility
    @State private var interactionStorage = MorphCodePaneInteraction()
    private let paneInteractionOverride: MorphCodePaneInteraction?
    private let detachedMacPaneThreadId: String?
    @State private var liveTailHeightBox = LiveTailHeightBox()

    private var interaction: MorphCodePaneInteraction {
        paneInteractionOverride ?? interactionStorage
    }

    private var copiedMessageId: String? {
        get { interaction.copiedMessageId }
        nonmutating set { interaction.copiedMessageId = newValue }
    }
    private var openedFile: MorphFileItem? {
        get { interaction.openedFile }
        nonmutating set { interaction.openedFile = newValue }
    }
    private var lightboxImage: MorphLightboxImageItem? {
        get { interaction.lightboxImage }
        nonmutating set { interaction.lightboxImage = newValue }
    }
    private var expandedApprovalDetailIds: Set<String> {
        get { interaction.expandedApprovalDetailIds }
        nonmutating set { interaction.expandedApprovalDetailIds = newValue }
    }
    private var submitScrollTriggerByThread: [String: Int] {
        get { interaction.submitScrollTriggerByThread }
        nonmutating set { interaction.submitScrollTriggerByThread = newValue }
    }
    private var olderAnchorRequest: MorphCodeOlderAnchorRequest? {
        get { interaction.olderAnchorRequest }
        nonmutating set { interaction.olderAnchorRequest = newValue }
    }
    private var editingMessageId: String? {
        get { interaction.editingMessageId }
        nonmutating set {
            interaction.editingMessageId = newValue
            if newValue == nil { interaction.editingThreadId = nil }
        }
    }
    private var revertCandidate: CodeMessage? {
        get { interaction.revertCandidate }
        nonmutating set { interaction.revertCandidate = newValue }
    }
    private var findMatchIndex: Int {
        get { interaction.findMatchIndex }
        nonmutating set { interaction.findMatchIndex = newValue }
    }
    private var findFocusToken: Int {
        get { interaction.findFocusToken }
        nonmutating set { interaction.findFocusToken = newValue }
    }
    private var findFocusAlwaysCenter: Bool {
        get { interaction.findFocusAlwaysCenter }
        nonmutating set { interaction.findFocusAlwaysCenter = newValue }
    }
    private var feedbackApprovalId: String? {
        get { interaction.feedbackApprovalId }
        nonmutating set { interaction.feedbackApprovalId = newValue }
    }
    private var boundAccessMode: CodeAccessMode {
        get { interaction.boundAccessMode }
        nonmutating set { interaction.boundAccessMode = newValue }
    }

    /// A drag carrying images is over the workspace, or over the composer's field, which takes drops itself.
    @State private var isWorkspaceDropTargeted = false
    @State private var isFieldDropTargeted = false
    /// Isolated popover state for `/` slash commands and `@`/`#` mentions so typing and filtering only
    /// redraw the floating popover overlay and never re-evaluate `composerDock` or change `safeAreaInsets`.
    @State private var popoverState = MorphCodeComposerPopoverState()
    /// Set while the composer's text changes because a mention or slash command was completed, so the completion opens no popover.
    @State private var isApplyingMention = false
    @State private var isApplyingSlash = false
    @State private var stableFastTextBindingBox = StableFastTextBindingBox()
    private static let warmThreadCapacity = 6
    @State private var ownedMacWarmDeckController = MorphMacWarmDeckController()
    private let externalMacWarmDeckController: MorphMacWarmDeckController?

    private var macWarmDeckController: MorphMacWarmDeckController {
        externalMacWarmDeckController ?? ownedMacWarmDeckController
    }
    /// Keeps the most recently visited thread scroll views mounted without triggering a second frame on warm
    /// revisits (LRU recency order lives outside SwiftUI observation and only `mountedKeys` publishes changes).
    @State private var warmThreadDeck = MorphWarmDeckStore(capacity: MorphCodeWorkspaceView.warmThreadCapacity)
    /// The queued request open for editing and its text.
    @State private var editingQueueItemId: String?
    /// Where ↑ ↓ stand in the sent-request history (0 is the latest), and the unsent text ↑ first stepped away from.
    @State private var promptHistoryIndex: Int? = nil
    @State private var promptHistorySavedDraft: String = ""
    /// Set while the composer's text changes because history filled it, so the change keeps the history position.
    @State private var isApplyingHistory = false
    @State private var voiceDictator = MorphVoiceDictator()
    @State private var composerTextBridge = MorphComposerTextBridge()
    @State private var voiceDictatedBeforeSession = false
    @State private var modelPickerOpenSerial = 0
    @State private var hostWindowBox = MorphWeakWindowBox()
    @State private var approvalKeyMonitor: Any?
    /// A window bound to one thread keeps its own composer inside an `@Observable` holder so keystrokes stay
    /// inside `MorphCodeObservationBoundary` instead of invalidating the conversation scroll view.
    @State private var boundDraft = MorphCodeBoundDraftHolder()
    @State private var composerChangeTracker = MorphCodeComposerChangeTracker()
    /// It picks its own model, effort and permission mode too, starting from the thread's.
    @State private var boundModel = "auto"
    @State private var boundEffort: CodeReasoningEffort = .medium

    /// The thread a secondary window shows regardless of the sidebar's selection; nil for the main window.
    public let boundThreadId: String?
    /// Whether this workspace host is currently visible (e.g., an active side chat tab); inactive bound tabs pause scroll observers.
    public let isBoundActive: Bool
    /// Hides the composer dock for read-only views such as subagent inspector tabs.
    public let isReadOnly: Bool

    static let columnWidth: CGFloat = 760
    static let horizontalPadding: CGFloat = 28

    /// - Parameter boundThreadId: Binds the view to one thread, as a secondary window does: it shows that thread
    ///   whatever the sidebar selects, keeps its own composer, model, effort and permission mode, and sends straight
    ///   to it. Nil follows the selection.
    public init(state: MorphAppState, topInset: CGFloat = 0, boundThreadId: String? = nil, isActive: Bool = true, isReadOnly: Bool = false) {
        self.state = state
        self.topInset = topInset
        self.boundThreadId = boundThreadId
        self.isBoundActive = isActive
        self.isReadOnly = isReadOnly
        self.paneInteractionOverride = nil
        self.detachedMacPaneThreadId = nil
        self.externalMacWarmDeckController = nil
    }

    /// Shell initializer that drives a sibling `MorphMacWarmDeck` outside `workspaceLifecycle` so thread switches
    /// never cascade `EnvironmentValues` or `NSHostingView.layout()` into mounted warm conversation panes.
    fileprivate init(
        state: MorphAppState,
        topInset: CGFloat,
        externalMacWarmDeckController: MorphMacWarmDeckController
    ) {
        self.state = state
        self.topInset = topInset
        self.boundThreadId = nil
        self.isBoundActive = true
        self.isReadOnly = false
        self.paneInteractionOverride = nil
        self.detachedMacPaneThreadId = nil
        self.externalMacWarmDeckController = externalMacWarmDeckController
    }

    /// Detached initializer used by `MorphMacWarmDeck` so each warm thread runs inside its own isolated
    /// `NSHostingView` without ever reading outer `@State` storage across view graphs.
    private init(
        detachedMacPaneThreadId: String,
        state: MorphAppState,
        interaction: MorphCodePaneInteraction,
        topInset: CGFloat,
        boundThreadId: String?,
        isActive: Bool = true,
        isReadOnly: Bool = false
    ) {
        self.state = state
        self.topInset = topInset
        self.boundThreadId = boundThreadId
        self.isBoundActive = isActive
        self.isReadOnly = isReadOnly
        self.paneInteractionOverride = interaction
        self.detachedMacPaneThreadId = detachedMacPaneThreadId
        self.externalMacWarmDeckController = nil
    }

    private var activeThread: CodeThread? {
        if let boundThreadId {
            return state.codeThread(id: boundThreadId)
        }
        return state.selectedCodeThread
    }

    /// The open thread's project, or on the new-thread screen the folder project picked there.
    private var activeProject: CodeProject? {
        let projectId = activeThread?.projectId ?? (boundThreadId == nil ? state.codeNewThreadDraft?.projectId : nil)
        return state.codeProjects.first { $0.id == projectId }
    }

    private var activeRun: CodeLiveRun? {
        if let thread = activeThread {
            return state.codeLiveRuns[thread.id]
        }
        return boundThreadId == nil ? state.pendingDraftCodeRun : nil
    }

    private var isActiveThreadLocal: Bool {
        if let tid = activeThread?.id {
            return state.isLocalCodeThread(tid)
        }
        return state.selectedCodeTarget == .local
    }

    private var messages: [CodeMessage] {
        guard let id = activeThread?.id else { return [] }
        return state.codeMessagesByThread[id] ?? []
    }

    /// Stored messages currently shown, excluding the duplicate server copy while the optimistic prompt finishes rising.
    private var shownMessages: [CodeMessage] {
        let hidingMessageId = activeRun?.pendingPrompt != nil ? activeRun?.submittedMessageId : nil
        return hidingMessageId == nil ? messages : messages.filter { $0.id != hidingMessageId }
    }

    private func syncPresentation(for threadId: String?, hasMessages: Bool, hasActiveRun: Bool) -> CodeThreadSyncPresentation {
        guard let threadId else { return .none }
        let box = state.codeThreadBox(for: threadId)
        return CodeThreadSyncPresentation.resolve(
            hasMessages: hasMessages,
            hasActiveRun: hasActiveRun,
            isLoading: box.isLoadingMessages,
            hasSyncedOnce: box.hasSyncedOnce,
            loadError: box.loadError,
            source: CodeThreadSyncSource.resolve(isLocalThread: box.isLocal, isMacOS: true)
        )
    }

    private func unobservedMessages(forThreadId threadId: String) -> [CodeMessage] {
        state.unobservedCodeMessages(for: threadId)
    }

    private func messages(forThreadId threadId: String) -> [CodeMessage] {
        unobservedMessages(forThreadId: threadId)
    }

    private func modelOptions(forBox box: CodeThreadBox?, threadId: String?) -> [CodeModelOption] {
        if box != nil {
            return state.cachedLocalCodeModels
        }
        return state.availableCodeModels(forThreadId: threadId)
    }

    private func bumpSubmitScrollTrigger(for threadId: String? = nil) {
        let key = threadId ?? activeThread?.id ?? ""
        if !key.isEmpty {
            state.codeThreadBox(for: key).submitScrollTrigger &+= 1
        } else {
            interaction.draftSubmitScrollTrigger &+= 1
        }
    }

    /// No thread opened yet. It shows the new-task home, where the composer lets the member choose where the work
    /// runs, as Codex does only before a conversation starts. An opened thread always shows its conversation, also
    /// while its messages are still loading, so the home never fades in over an existing conversation.
    private var isConversationEmpty: Bool {
        activeThread == nil && activeRun == nil
    }

    /// Loads an image or a file of the given thread (or the active thread/draft), from this Mac or the server.
    private func fileLoader(for thread: CodeThread?, isLocal explicitIsLocal: Bool? = nil) -> (String) async -> Data? {
        let projectId: String?
        let threadId: String?
        let isLocal: Bool
        if let thread {
            projectId = thread.projectId
            threadId = thread.id
            isLocal = explicitIsLocal ?? state.isLocalCodeThread(thread.id)
        } else {
            projectId = activeProject?.id
            threadId = activeThread?.id
            isLocal = explicitIsLocal ?? (threadId.map { state.isLocalCodeThread($0) } ?? isActiveThreadLocal)
        }
        return { source in
            await state.loadCodeFileData(source: source, projectId: projectId, threadId: threadId, isLocal: isLocal)
        }
    }

    /// Loads an image or a file of the open thread, from this Mac or the server.
    private var activeFileLoader: (String) async -> Data? {
        fileLoader(for: activeThread)
    }

    /// Ask in Side Chat on text selected in a thread's answers. Inside a side chat itself, Quote (⌘L) already
    /// targets that side chat, so no duplicate Ask in Side Chat action is offered.
    /// Opens a web link from the conversation in the browser tab of the right panel.
    private var openLinkInMorphAction: MorphOpenLinkInMorphAction {
        let appState = state
        return MorphOpenLinkInMorphAction(identity: "code-browser-tab") { url in
            appState.openCodeBrowserTab(url: url.absoluteString)
        }
    }

    private func askInSideChatAction(for thread: CodeThread?) -> MorphAskInSideChatAction? {
        guard let thread,
              CodeSideChatQuotePolicy.supportsAskInSideChat(threadIsSideChat: thread.isSideChat) else {
            return nil
        }
        let appState = state
        return MorphAskInSideChatAction(identity: thread.id) { quote in
            Task { await appState.quoteSelectionInSideChat(for: thread, quote: quote) }
        }
    }

    /// Opens `path:line` from answers and steps in the reader, for the given thread's project. A path inside the
    /// thread's worktree or the project's folder becomes relative to it, the way the reader loads files.
    /// Quotes a selection from this conversation into the composer of the window showing it: the shared composer
    /// for the main window, the window's own for a bound one. A thread still being made has nothing to quote.
    private func quoteSelectionAction(for thread: CodeThread?) -> MorphQuoteSelectionAction? {
        guard let threadId = thread?.id else { return nil }
        let appState = state
        if boundThreadId == nil {
            return MorphQuoteSelectionAction(identity: "main|\(threadId)") { quote in
                appState.addCodeComposerQuote(quote)
            }
        }
        let draft = boundDraft
        let focused = $composerFocused
        return MorphQuoteSelectionAction(identity: "bound|\(threadId)") { quote in
            let text = CodeQuote.normalized(quote.text)
            guard !text.isEmpty else { return }
            if !draft.quotes.contains(where: { $0.text == text }) {
                guard draft.quotes.count < CodeQuote.maxCount else {
                    appState.showInfo(L("A request quotes up to %@ passages.", CodeQuote.maxCount))
                    return
                }
                var kept = quote
                kept.text = text
                draft.quotes.append(kept)
            }
            focused.wrappedValue = true
        }
    }

    private func openFileLocationAction(for thread: CodeThread?) -> MorphOpenFileLocationAction? {
        let appState = self.state
        let projectId: String?
        let worktreePath: String?
        if let thread {
            projectId = thread.projectId
            worktreePath = thread.worktreePath
        } else {
            projectId = activeProject?.id
            worktreePath = nil
        }
        guard let projectId, !projectId.isEmpty else { return nil }
        let threadId = thread?.id
        let identity = "\(projectId)|\(threadId ?? "")|\(worktreePath ?? "")"
        return MorphOpenFileLocationAction(identity: identity) { path, line in
            let workspacePath = appState.codeProjects.first { $0.id == projectId }?.workspacePath
            let roots = [worktreePath, workspacePath]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
            appState.openCodeFileInReader(
                projectId: projectId,
                threadId: threadId,
                path: Self.workspaceRelativePath(path, roots: roots),
                line: line
            )
        }
    }

    static func workspaceRelativePath(_ path: String, roots: [String]) -> String {
        for root in roots {
            let folder = root.hasSuffix("/") ? root : root + "/"
            if path.hasPrefix(folder) {
                return String(path.dropFirst(folder.count))
            }
        }
        return path.hasPrefix("./") ? String(path.dropFirst(2)) : path
    }

    /// The files the + menu, the file panel and Files offer: images and the documents and code a request can carry.
    static let attachableTypes: [UTType] = [.image, .pdf, .commaSeparatedText, .json, .text, .sourceCode, .zip, .data]

    private func openSubagentTabEnvironmentAction(fixedThreadId: String?) -> OpenCodeSubagentTabAction {
        let scope = "\(ObjectIdentifier(state).hashValue)|\(fixedThreadId ?? boundThreadId ?? "__selected__")"
        return OpenCodeSubagentTabAction(scopeKey: scope) { [weak state, fixedThreadId, boundThreadId] block in
            guard let state else { return }
            let tid = fixedThreadId ?? boundThreadId ?? state.selectedCodeThreadId
            let thread = tid.flatMap { state.codeThread(id: $0) }
            let ownerParentId = (thread?.isSubagent == true)
                ? (thread?.parentThreadId ?? state.selectedCodeThreadId)
                : tid
            state.openCodeSubagentTab(block: block, parentThreadId: ownerParentId)
        }
    }

    public var body: some View {
        if let detachedTid = detachedMacPaneThreadId {
            conversationPane(forThreadId: detachedTid, isActive: isBoundActive, isIsolatedMacPane: true)
                .environment(\.openCodeSubagentTab, openSubagentTabEnvironmentAction(fixedThreadId: detachedTid))
        } else if externalMacWarmDeckController == nil {
            // Host the owned warm deck as a sibling outside `workspaceLifecycle` and `.safeAreaInset(edge: .bottom)`
            // — matching `MorphCodeMacDeckShell` — so Side Chat and secondary thread windows extend behind the
            // composer fade and apply `additionalSafeAreaInsets.bottom` exactly once.
            ZStack {
                AnymorphColor.bgBase
                MorphMacWarmDeck(controller: ownedMacWarmDeckController)
                    .equatable()
                workspaceLifecycle(workspaceChrome)
                    .environment(\.openCodeSubagentTab, openSubagentTabEnvironmentAction(fixedThreadId: nil))
            }
        } else {
            workspaceLifecycle(workspaceChrome)
                .environment(\.openCodeSubagentTab, openSubagentTabEnvironmentAction(fixedThreadId: nil))
        }
    }

    /// The conversation or the new-task home, with the find bar, the thread menu and the composer dock.
    private var workspaceChrome: some View {
        // `safeAreaInset(edge: .bottom)` asks its primary view for its minimum size on layout updates, which would
        // otherwise descend into the ScrollView's content and re-measure streaming text multiple times per delta.
        // An overlay over `Color.clear` takes the final bounds directly while still receiving the bottom safe-area inset.
        Color.clear
            .overlay {
                GeometryReader { proxy in
                    ZStack {
                        if isConversationEmpty {
                            emptyState
                                .background(AnymorphColor.bgBase)
                                .transition(.asymmetric(
                                    insertion: .opacity,
                                    removal: reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -14))
                                ))
                        } else {
                            conversationDeck(size: proxy.size)
                                .transition(.opacity)
                        }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .animation(reduceMotion ? AnymorphMotion.fast : AnymorphMotion.submit, value: isConversationEmpty)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.clear)
            .onChange(of: isConversationEmpty, initial: true) { _, empty in
                if empty {
                    macWarmDeckController.setDeckVisible(false)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { inset in
                let effectiveInset: CGFloat = isReadOnly ? 0 : inset
                if abs(interaction.composerSafeAreaBottom - effectiveInset) > 0.5 {
                    interaction.composerSafeAreaBottom = effectiveInset
                }
                macWarmDeckController.updateComposerBottomInset(effectiveInset)
            }
        .overlay(alignment: .top) {
            VStack(spacing: 6) {
                if let thread = activeThread, hasThreadStateBanner(thread) {
                    threadStateBanner(thread)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                if boundThreadId == nil, state.isCodeThreadFindPresented, activeThread != nil {
                    findBar
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.top, topInset + 10)
            .padding(.horizontal, Self.horizontalPadding)
            .withoutAnimationOnThreadSwitch(activeThread?.id)
        }
        .animation(AnymorphMotion.fast, value: state.isCodeThreadFindPresented)
        .animation(AnymorphMotion.fast, value: activeThread.map(hasThreadStateBanner) == true)
        .onChange(of: state.isCodeThreadFindPresented) { _, presented in
            if presented {
                state.clearCodeQuoteJumpHighlight()
            } else {
                state.isCodeThreadFindFieldFocused = false
                state.codeThreadFindPendingSelection = nil
                interaction.clearAsyncFind()
            }
        }
        .onChange(of: state.selectedCodeThreadId) { _, nextThreadId in
            if boundThreadId == nil, state.codeQuoteJumpRequest?.threadId != nextThreadId {
                state.clearCodeQuoteJumpHighlight()
            }
        }
        .onChange(of: state.codeThreadFindStepSeq) { _, _ in
            guard boundThreadId == nil, state.isCodeThreadFindPresented else { return }
            moveFindMatch(by: state.codeThreadFindStepDelta)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !isReadOnly {
                MorphCodeObservationBoundary {
                    composerDock()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            if abs(interaction.composerDockHeight - height) > 0.5 {
                                interaction.composerDockHeight = height
                            }
                        }
                        .onChange(of: composerExternalSyncRevision, initial: true) { _, _ in
                            syncAfterProgrammaticComposerChange()
                        }
                        .modifier(BoundDraftSync(
                            isBound: boundThreadId != nil,
                            textVersion: boundDraft.externalSyncRevision,
                            attachments: boundDraft.attachments,
                            quotes: boundDraft.quotes,
                            revision: boundDraftRevision,
                            persist: persistBoundDraft,
                            reload: loadBoundDraft
                        ))
                }
            }
        }
        .overlay(alignment: .bottom) {
            if !isReadOnly {
                MorphCodeObservationBoundary {
                    composerFloatingPopoverOverlay()
                }
            }
        }
    }

    private var isCodeWorkspaceVisible: Bool {
        state.codeDestination == .threads
    }

    private func syncWorkspaceVisibility(_ isVisible: Bool) {
        if boundThreadId == nil {
            macWarmDeckController.setDeckVisible(
                MacWarmDeckLayoutPolicy.isDeckVisible(
                    isBoundWorkspace: false,
                    isBoundActive: isBoundActive,
                    isMainCodeWorkspaceVisible: isVisible,
                    isConversationEmpty: isConversationEmpty,
                    hasActiveThread: activeThread != nil
                )
            )
        }
        guard boundThreadId == nil else { return }
        state.isCodeThreadOnScreen = isVisible
        if isVisible {
            if let threadId = activeThread?.id {
                state.markCodeThreadReadIfViewing(threadId)
            }
            state.prewarmVoiceTranscriptionSession()
        } else {
            voiceDictator.stop()
            composerFocused = false
        }
    }

    private func workspaceLifecycle(_ content: some View) -> some View {
        let visibleWorkspace = content
            // The open thread is on screen while this view is: beside the sidebar on a Mac, once opened on a phone.
            // A window bound to one thread leaves the main window's flag alone.
            .onAppear {
                if boundThreadId == nil {
                    state.isCodeThreadOnScreen = isCodeWorkspaceVisible
                    if isCodeWorkspaceVisible, let threadId = activeThread?.id {
                        state.markCodeThreadReadIfViewing(threadId)
                    }
                }
                if isCodeWorkspaceVisible || boundThreadId != nil {
                    state.prewarmVoiceTranscriptionSession()
                }
            }
            .onDisappear {
                if boundThreadId == nil {
                    state.isCodeThreadOnScreen = false
                    state.clearStickyTriageSelection()
                }
                cancelMentionSearchTasks()
                composerChangeTracker.boundDraftPersistTask?.cancel()
                composerChangeTracker.boundDraftPersistTask = nil
                voiceDictator.stop()
            }
            .background {
                ZStack {
                    CodeWorkspaceVisibilityObserver(state: state) { isVisible in
                        syncWorkspaceVisibility(isVisible)
                    }
                    if let boundThreadId {
                        CodeBoundLiveRunVisibilityObserver(
                            box: state.codeThreadBox(for: boundThreadId),
                            isActive: isBoundActive
                        )
                    }
                }
            }
            .task(id: boundThreadId == nil ? "\(activeThread?.id ?? "")|\(state.localBridgeOnline)" : nil) {
                // Ensures the open thread always hydrates from local cache + bridge once the local bridge comes online.
                guard boundThreadId == nil, let threadId = activeThread?.id else { return }
                state.markCodeThreadReadIfViewing(threadId)
                let box = state.codeThreadBox(for: threadId)
                let needsFetch = CodeThreadSyncPresentation.shouldFetchOnOpen(
                    hasMessages: state.hasUnobservedCodeMessages(for: threadId),
                    hasSyncedOnce: box.hasSyncedOnce,
                    hasLoadError: box.loadError != nil,
                    isLoading: box.isLoadingMessages
                )
                if needsFetch {
                    await state.hydrateAndLoadCodeMessages(threadId: threadId)
                }
            }
            .task(id: boundThreadId.map { "\($0)|\(state.localBridgeOnline)" }) {
                guard let boundThreadId else { return }
                loadBoundSettings()
                loadBoundDraft()
                state.markCodeThreadReadIfViewing(boundThreadId, allowBoundWindow: true)
                let box = state.codeThreadBox(for: boundThreadId)
                let needsFetch = CodeThreadSyncPresentation.shouldFetchOnOpen(
                    hasMessages: state.hasUnobservedCodeMessages(for: boundThreadId),
                    hasSyncedOnce: box.hasSyncedOnce,
                    hasLoadError: box.loadError != nil,
                    isLoading: box.isLoadingMessages
                )
                if needsFetch {
                    await state.hydrateAndLoadCodeMessages(threadId: boundThreadId)
                }
            }
        return visibleWorkspace
            .onChange(of: activeThread?.unreadCount ?? 0) { _, unread in
                guard unread > 0 else { return }
                if let boundThreadId {
                    state.markCodeThreadReadIfViewing(boundThreadId, allowBoundWindow: true)
                } else if let threadId = activeThread?.id {
                    state.markCodeThreadReadIfViewing(threadId)
                }
            }
            // ⌥⌘S, ⇧⌘L, `/side` and Ask in Side Chat put the focus in the side chat they show, once it is on screen.
            .onChange(of: state.codeSideChatFocusRequest) { _, _ in
                takeSideChatFocusIfRequested()
            }
            .onAppear {
                if boundThreadId != nil {
                    loadBoundDraft()
                }
                takeSideChatFocusIfRequested()
            }
            // Skills become / commands; a project brings its own.
            .task(id: "\(activeProject?.id ?? "__global__"):\(state.selectedCodeTarget.rawValue)") {
                await state.refreshCodeSkills(projectId: activeProject?.id)
            }
            .morphFilePreview(
                Binding(get: { interaction.openedFile }, set: { interaction.openedFile = $0 }),
                load: activeFileLoader,
                openInPanel: filePanelOpener
            ) { message in
                state.showError(message)
            }
            .morphImagePreview(
                Binding(get: { interaction.lightboxImage }, set: { interaction.lightboxImage = $0 })
            )
            .sheet(isPresented: Binding(
                get: { boundThreadId == nil && state.codeHandoffSheetThreadId != nil },
                set: { if !$0 { state.codeHandoffSheetThreadId = nil } }
            )) {
                if let tid = state.codeHandoffSheetThreadId {
                    MorphCodeHandoffSheet(state: state, threadId: tid)
                }
            }
            .background { MorphWindowReader(box: hostWindowBox) }
            .onAppear {
                if approvalKeyMonitor == nil {
                    approvalKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                        handleUnfocusedApprovalKey(event)
                    }
                }
            }
            .onDisappear {
                if let monitor = approvalKeyMonitor {
                    NSEvent.removeMonitor(monitor)
                    approvalKeyMonitor = nil
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .morphOpenModelPickerRequested)) { notification in
                guard isWorkspaceShortcutTarget else { return }
                let request = notification.object as? MorphModelPickerShortcutRequest
                if let targetWindow = request?.window,
                   let myWindow = hostWindowBox.window,
                   targetWindow !== myWindow {
                    return
                }
                request?.handled = true
                modelPickerOpenSerial += 1
            }
            .onDrop(
                of: MorphImageDropDelegate.acceptedTypes,
                delegate: MorphImageDropDelegate(isTargeted: $isWorkspaceDropTargeted) { picked in
                    attachPicked(picked)
                }
            )
            .onChange(of: activeThread?.id) { _, _ in
                voiceDictator.stop()
                promptHistoryIndex = nil
                clearActiveMentionAndCancel()
                let nextText = composerText
                composerChangeTracker.previousText = nextText
                clearActiveSlash()
                popoverState.highlightedIndex = 0
            }
            // The first draft can mount after the request (or without a request on first launch).
            .onChange(of: boundThreadId == nil && isCodeWorkspaceVisible && state.selectedCodeThreadId == nil, initial: true) { _, enteringDraft in
                if enteringDraft, !state.isCodeInspectorFullView, !state.isCommandPalettePresented,
                   !state.isSettingsPresented, !state.isCodeArchivePresented, !MorphOverlayKeyState.shared.isActive {
                    composerFocused = true
                }
            }
            .onChange(of: interaction.requestComposerFocusSeq) { _, _ in
                composerFocused = true
            }
            .onChange(of: state.codeComposerFocusRequest) { _, _ in
                // Main-window actions must never move focus into a side chat or a detached window.
                if boundThreadId == nil {
                    composerFocused = true
                }
            }
            .onChange(of: voiceDictator.errorMessage) { _, message in
                guard let message else { return }
                voiceDictator.errorMessage = nil
                state.showError(message)
            }
            .onAppear {
                bindComposerTextBridge()
            }
    }

    private func bindComposerTextBridge() {
        composerTextBridge.onUserTextChange = { text in
            voiceDictator.syncUserEdit(text)
        }
        composerTextBridge.onSelectionChange = { range in
            voiceDictator.syncUserSelection(range)
            if let active = popoverState.activeSlash, active.usesUTF16Offsets {
                if range.length > 0 || range.location < active.start || range.location > active.end {
                    clearActiveSlash()
                    popoverState.highlightedIndex = 0
                }
            }
        }
        composerTextBridge.onMarkedTextCommitted = { committed in
            voiceDictator.flushDeferredPatchAfterIMECommit(committed)
        }
    }

    /// The main window opens files in the same resizable inspector as web previews.
    /// A window bound to one thread has no inspector, so it keeps the sheet.
    private var filePanelOpener: ((MorphFileItem, @escaping (String) async -> Data?) -> Void)? {
        guard boundThreadId == nil else { return nil }
        let state = state
        return { file, load in state.openCodeInspectorFile(file, load: load) }
    }

    // MARK: - ⌘F Find

    private func shownMessages(forThreadId threadId: String?, hidingMessageId: String?) -> [CodeMessage] {
        guard let threadId else { return [] }
        let raw = messages(forThreadId: threadId)
        guard let hidingMessageId else { return raw }
        return raw.filter { $0.id != hidingMessageId }
    }

    private func hidingMessageId(forThreadId threadId: String?, isActive: Bool, isIsolatedMacPane: Bool) -> String? {
        if let tid = threadId {
            guard let run = state.codeLiveRuns[tid] else { return nil }
            if !isIsolatedMacPane && !isActive { return nil }
            return run.pendingPrompt != nil ? run.submittedMessageId : nil
        }
        guard isActive, boundThreadId == nil, let run = state.pendingDraftCodeRun else { return nil }
        return run.pendingPrompt != nil ? run.submittedMessageId : nil
    }

    /// All visible occurrence-level matches in the active thread from the off-`@MainActor` async search cache.
    private var findResult: CodeThreadFindResult {
        guard state.isCodeThreadFindPresented,
              let tid = activeThread?.id,
              interaction.activeFindThreadId == tid else {
            return .empty
        }
        return interaction.activeFindResult
    }

    private var activeFindMatch: CodeThreadFindMatch? {
        let matches = findResult.matches
        guard !matches.isEmpty else { return nil }
        return matches[min(max(0, findMatchIndex), matches.count - 1)]
    }

    private func scheduleFindSearch(
        consumePendingSelection: Bool,
        debounceMs: UInt64,
        force: Bool = false,
        stepDeltaAfterSearch: Int? = nil
    ) {
        guard state.isCodeThreadFindPresented, let tid = activeThread?.id else {
            interaction.clearAsyncFind()
            return
        }
        let normalizedQuery = CodeThreadFind.normalizeQuery(ComposerTextMetrics.sanitizedSingleLineQuery(state.codeThreadFindQuery))
        let pending = consumePendingSelection ? state.codeThreadFindPendingSelection : nil
        let box = state.codeThreadBox(for: tid)
        let revision = box.messagesRevision
        let hiding = hidingMessageId(forThreadId: tid, isActive: true, isIsolatedMacPane: false)
        if !force
            && stepDeltaAfterSearch == nil
            && pending == nil
            && interaction.lastSyncedFindQuery == normalizedQuery
            && interaction.activeFindThreadId == tid
            && interaction.cachedFindKeyMatches(threadId: tid, messagesRevision: revision, hidingMessageId: hiding, normalizedQuery: normalizedQuery) {
            return
        }
        let matchingSelection: CodeThreadFindSelection? = {
            guard let pending, pending.text == normalizedQuery else { return nil }
            return pending
        }()
        if consumePendingSelection, pending != nil {
            state.codeThreadFindPendingSelection = nil
        }
        let snapshotMessages = shownMessages(forThreadId: tid, hidingMessageId: hiding)
        interaction.scheduleAsyncFind(
            threadId: tid,
            messagesRevision: revision,
            hidingMessageId: hiding,
            query: normalizedQuery,
            messages: snapshotMessages,
            debounceMs: debounceMs
        ) { [weak interaction] result in
            guard let interaction else { return }
            let matches = result.matches
            interaction.lastSyncedFindQuery = normalizedQuery
            if let delta = stepDeltaAfterSearch {
                guard !matches.isEmpty else {
                    interaction.findMatchIndex = 0
                    return
                }
                let initial = CodeThreadFind.initialMatchIndex(in: matches, preferredSelection: matchingSelection)
                interaction.findMatchIndex = CodeThreadFind.stepMatchIndex(current: initial, count: matches.count, delta: delta)
                interaction.findFocusAlwaysCenter = true
                interaction.findFocusToken &+= 1
            } else {
                interaction.findMatchIndex = CodeThreadFind.initialMatchIndex(in: matches, preferredSelection: matchingSelection)
                // Opening ⌘F from a text selection keeps the viewport steady unless the match would be obscured.
                interaction.findFocusAlwaysCenter = matchingSelection == nil
                if !matches.isEmpty {
                    interaction.findFocusToken &+= 1
                }
            }
        }
    }

    private func hasThreadStateBanner(_ thread: CodeThread) -> Bool {
        thread.isEffectivelyArchived || state.isCodeThreadSnoozed(thread)
    }

    /// Slim banner shown at the top of an archived or snoozed (timer or schedule-linked) thread.
    @ViewBuilder
    private func threadStateBanner(_ thread: CodeThread) -> some View {
        let isArchived = thread.isEffectivelyArchived
        let isSnoozed = !isArchived && state.isCodeThreadSnoozed(thread)
        let linkedSnoozeSchedule = isSnoozed ? state.codeSchedule(id: thread.snoozedScheduleId) : nil

        HStack(spacing: 10) {
            Image(systemName: bannerIcon(isArchived: isArchived, linkedSchedule: linkedSnoozeSchedule))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(AnymorphColor.fgSecondary)
            Text(bannerText(isArchived: isArchived, linkedSchedule: linkedSnoozeSchedule, thread: thread))
                .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgSecondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            if isArchived {
                Button(L("Unarchive")) {
                    Task { await state.archiveCodeThread(id: thread.id, archived: false) }
                }
                .morphPill(.secondary)
            } else if isSnoozed {
                if let schedule = linkedSnoozeSchedule {
                    Button(L("Run Now")) {
                        Task { await state.runCodeScheduleNow(schedule) }
                    }
                    .morphPill(.secondary)
                    Button(L("Edit")) {
                        state.editCodeSchedule(schedule)
                    }
                    .morphPill(.plain)
                } else {
                    Button(L("Add Instruction")) {
                        state.codeSmartSnoozeThread = thread
                    }
                    .morphPill(.plain)
                }
                Button(L("Wake Now")) {
                    Task { await state.wakeCodeThread(id: thread.id) }
                }
                .morphPill(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: Self.columnWidth)
        .morphSurfaceBackground(
            in: RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous),
            overlapsContent: true
        )
        .overlay(
            RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous)
                .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
        )
    }

    private func bannerIcon(isArchived: Bool, linkedSchedule: CodeSchedule?) -> String {
        if isArchived { return "archivebox" }
        return linkedSchedule != nil ? "clock.badge.checkmark" : "moon.zzz"
    }

    private func bannerText(isArchived: Bool, linkedSchedule: CodeSchedule?, thread: CodeThread) -> String {
        if isArchived {
            return L("This thread is archived. Sending a message will automatically restore it to the list.")
        }
        if let schedule = linkedSchedule {
            if let next = MorphCodeScheduledView.runTime(schedule.nextRunAt ?? thread.snoozedUntil) {
                return L("Snoozed until %1$@ — will run “%2$@” and return to Review.", next, schedule.title)
            }
            return L("Snoozed until scheduled run “%@”.", schedule.title)
        }
        if thread.isIndefinitelySnoozed {
            return L("Snoozed indefinitely.")
        }
        if let until = MorphCodeScheduledView.runTime(thread.snoozedUntil) {
            return L("Snoozed until %@.", until)
        }
        return L("This thread is snoozed.")
    }

    private var findBar: some View {
        let matches = findResult.matches
        let hasQuery = !CodeThreadFind.normalizeQuery(state.codeThreadFindQuery).isEmpty
        let position = matches.isEmpty ? 0 : min(max(0, findMatchIndex), matches.count - 1) + 1
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(AnymorphColor.fgTertiary)
            MorphFindBarTextField(
                text: $state.codeThreadFindQuery,
                placeholder: L("Find in thread"),
                focusSeq: state.codeThreadFindFocusSeq,
                onFocusChange: { focused in
                    state.isCodeThreadFindFieldFocused = focused
                },
                onNext: { moveFindMatch(by: 1) },
                onPrevious: { moveFindMatch(by: -1) },
                onClose: { closeFind() }
            )
            .frame(minWidth: 150, maxHeight: 20)
            if hasQuery {
                Text("\(position)/\(matches.count)")
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                    .fixedSize()
            }
            findBarButton("chevron.up", label: L("Previous match"), disabled: matches.isEmpty) { moveFindMatch(by: -1) }
            findBarButton("chevron.down", label: L("Next match"), disabled: matches.isEmpty) { moveFindMatch(by: 1) }
            findBarButton("xmark", label: L("Close · Esc"), disabled: false) { closeFind() }
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(height: 34)
        .frame(maxWidth: 420)
        .morphFloatingGlass(.capsule, in: Capsule())
        .morphMacFocusPreserveRegion()
        .onAppear {
            scheduleFindSearch(consumePendingSelection: true, debounceMs: 0, force: true)
        }
        .onChange(of: state.codeThreadFindQuery) { _, newValue in
            let sanitized = ComposerTextMetrics.sanitizedSingleLineQuery(newValue, maxLength: 500)
            if sanitized != newValue {
                state.codeThreadFindQuery = sanitized
                return
            }
            let immediate = state.codeThreadFindPendingSelection != nil || CodeThreadFind.normalizeQuery(sanitized).isEmpty
            scheduleFindSearch(consumePendingSelection: true, debounceMs: immediate ? 0 : 70)
        }
        .onChange(of: state.codeThreadFindFocusSeq) { _, _ in
            if state.codeThreadFindPendingSelection != nil {
                scheduleFindSearch(consumePendingSelection: true, debounceMs: 0, force: true)
            }
        }
        .onChange(of: activeThread?.id) { _, _ in
            scheduleFindSearch(consumePendingSelection: false, debounceMs: 0, force: true)
        }
        .onChange(of: activeThread.map { state.codeThreadBox(for: $0.id).messagesRevision } ?? 0) { _, _ in
            guard !CodeThreadFind.normalizeQuery(state.codeThreadFindQuery).isEmpty else { return }
            scheduleFindSearch(consumePendingSelection: false, debounceMs: 70, force: true)
        }
    }

    private func findBarButton(_ symbol: String, label: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(disabled ? AnymorphColor.fgDisabled : AnymorphColor.fgSecondary)
                .frame(width: 24, height: 24)
                .modifier(MorphComposerHoverPlate(cornerRadius: AnymorphRadius.xxl))
        }
        .buttonStyle(.morphPlain)
        .disabled(disabled)
        .help(label)
        .accessibilityLabel(label)
    }

    private func moveFindMatch(by delta: Int) {
        let normalized = CodeThreadFind.normalizeQuery(ComposerTextMetrics.sanitizedSingleLineQuery(state.codeThreadFindQuery))
        guard !normalized.isEmpty else { return }
        if let tid = activeThread?.id,
           (interaction.activeFindThreadId != tid || interaction.activeFindQuery != normalized) {
            scheduleFindSearch(consumePendingSelection: true, debounceMs: 0, force: true, stepDeltaAfterSearch: delta)
            return
        }
        let count = findResult.matches.count
        guard count > 0 else { return }
        findMatchIndex = CodeThreadFind.stepMatchIndex(current: findMatchIndex, count: count, delta: delta)
        findFocusAlwaysCenter = true
        findFocusToken &+= 1
    }

    private func closeFind() {
        interaction.clearAsyncFind()
        state.isCodeThreadFindPresented = false
        state.isCodeThreadFindFieldFocused = false
        state.codeThreadFindPendingSelection = nil
        composerFocused = true
    }

    // MARK: - Conversation (Codex / Antigravity Document Flow)

    /// Keeps up to `warmThreadCapacity` recently opened threads mounted in a `ZStack` so switching between recent
    /// sessions swaps layers in 0ms without tearing down or rebuilding `NSScrollView` / Markdown trees.
    /// Each pane uses a concrete `_FrameLayout(width:height:)` so `ZStack` and `.overlay` never call
    /// `ScrollViewUtilities.sizeThatFits` down into off-screen Markdown/Grid subtrees, and omits `.disabled(...)`
    /// so switching active panes never mutates `EnvironmentValues.isEnabled` across every child view.
    @ViewBuilder
    private func conversationDeck(size: CGSize) -> some View {
        Group {
            if let activeId = activeThread?.id {
                let sharedInteraction = interaction
                let sharedState = state
                let sharedTopInset = topInset
                let sharedBoundThreadId = boundThreadId
                let sharedReadOnly = isReadOnly
                let sharedWindowVisibility = windowVisibility
                let sharedTabPaneVisibility = tabPaneVisibility
                let makeMacPane: (String) -> AnyView = { tid in
                    let sharedBoundActive = isBoundActive
                    return AnyView(
                        MorphMacWarmPaneHost(
                            windowVisibility: sharedWindowVisibility,
                            paneVisibility: sharedTabPaneVisibility
                        ) {
                            MorphCodeWorkspaceView(
                                detachedMacPaneThreadId: tid,
                                state: sharedState,
                                interaction: sharedInteraction,
                                topInset: sharedTopInset,
                                boundThreadId: sharedBoundThreadId,
                                isActive: sharedBoundActive,
                                isReadOnly: sharedReadOnly
                            )
                        }
                    )
                }
                // Both `MorphCodeMacDeckShell` and standalone macOS workspaces host `MorphMacWarmDeck` as a sibling
                // outside `workspaceLifecycle` and `.safeAreaInset(edge: .bottom)` so thread switches never propagate
                // `EnvironmentValues` into child `NSHostingView`s and bottom composer insets are never doubled;
                // this overlay only drives the controller imperatively and passes all clicks through.
                Color.clear
                    .allowsHitTesting(false)
                .frame(width: size.width, height: size.height)
                .onChange(of: activeId, initial: true) { _, newId in
                    if boundThreadId == nil {
                        warmThreadDeck.recordVisit(newId)
                        // Prune any deleted threads lazily using `@ObservationIgnored codeThreadsById` so
                        // `conversationDeck` never subscribes to `state.codeThreads.count`.
                        let surviving = Set(warmThreadDeck.mountedKeys.filter { state.codeThreadsById[$0] != nil })
                        warmThreadDeck.prune(keeping: surviving, active: newId)
                    }
                    let mountedIds = boundThreadId != nil
                        ? [newId]
                        : warmThreadDeck.effectiveMountedKeys(active: newId)
                    let deckVisible = MacWarmDeckLayoutPolicy.isDeckVisible(
                        isBoundWorkspace: boundThreadId != nil,
                        isBoundActive: isBoundActive,
                        isMainCodeWorkspaceVisible: boundThreadId == nil ? isCodeWorkspaceVisible : true,
                        isConversationEmpty: isConversationEmpty,
                        hasActiveThread: true
                    )
                    macWarmDeckController.setDeckVisible(deckVisible)
                    macWarmDeckController.sync(
                        activeThreadId: newId,
                        mountedIds: mountedIds,
                        composerBottomInset: sharedInteraction.composerSafeAreaBottom,
                        isReadOnly: sharedReadOnly,
                        makePane: makeMacPane
                    )
                }
                .onChange(of: isBoundActive) { _, active in
                    if boundThreadId != nil {
                        let deckVisible = MacWarmDeckLayoutPolicy.isDeckVisible(
                            isBoundWorkspace: true,
                            isBoundActive: active,
                            isMainCodeWorkspaceVisible: true,
                            isConversationEmpty: isConversationEmpty,
                            hasActiveThread: true
                        )
                        macWarmDeckController.setDeckVisible(deckVisible)
                    }
                }
                .onDisappear {
                    macWarmDeckController.setDeckVisible(false)
                }
            } else {
                // Pending draft turn before the newly created thread arrives from the server.
                conversationPane(forThreadId: nil, isActive: true, isIsolatedMacPane: false)
                    .background(AnymorphColor.bgBase)
                    .frame(width: size.width, height: size.height)
            }
        }
        .morphDialog(item: Binding(get: { interaction.revertCandidate }, set: { interaction.revertCandidate = $0 })) { reply in
            MorphDialogContent(
                title: L("Revert File Changes from This Turn?"),
                message: L("Restores files modified in this turn to their prior state. Files modified afterward are left untouched."),
                confirmTitle: L("Revert Files (%@)", reply.fileChanges?.count ?? 0),
                isDestructive: true
            ) { _ in
                await state.revertCodeTurn(threadId: reply.threadId, messageId: reply.id)
            }
        }
    }

    private func conversationPane(forThreadId threadId: String?, isActive: Bool, isIsolatedMacPane: Bool = false) -> some View {
        let box: CodeThreadBox? = threadId.map { state.codeThreadBox(for: $0) }
        let paneThread: CodeThread? = box?.thread
        // A run started here knows the request it answers once the server stores it; one started elsewhere answers
        // the latest request.
        let paneRun: CodeLiveRun? = box != nil
            ? box?.liveRun
            : (boundThreadId == nil ? state.pendingDraftCodeRun : nil)
        let hasLiveRun = paneRun != nil
        let isPaneSelected: Bool = {
            if let box {
                if isIsolatedMacPane {
                    return boundThreadId != nil ? (boundThreadId == threadId && isActive) : box.isSelected
                }
                return isActive
            }
            return isActive
        }()
        let runningRequestId = paneRun?.submittedMessageId
        let runningRequestPending = paneRun.map { $0.submittedMessageId == nil && $0.pendingPrompt != nil } ?? false
        let hidingMessageId: String? = {
            guard let run = paneRun else { return nil }
            if !isIsolatedMacPane && !isActive { return nil }
            return run.pendingPrompt != nil ? run.submittedMessageId : nil
        }()
        let messagesRevision = box?.messagesRevision ?? 0
        let hasMoreFromServer = box?.hasMoreFromServer ?? false
        let paneApprovals = box?.approvals ?? []
        let approvalSignature = paneApprovals.map { "\($0.id):\($0.status)" }
        let isPlanMode = paneThread?.accessMode == .plan
        let hasPendingPlan = (paneRun?.approval?.actionKind == "plan_approval")
            || paneApprovals.contains { $0.actionKind == "plan_approval" && $0.status == "pending" }
        let paneEditingId: String? = {
            if isIsolatedMacPane {
                return isPaneSelected && (interaction.editingThreadId == threadId) ? interaction.editingMessageId : nil
            }
            return isActive ? editingMessageId : nil
        }()
        // Short-circuit on `isPaneSelected` BEFORE reading `isCodeThreadFindPresented` or `interaction.activeFindResult`
        // so inactive warm panes never observe `⌘F` queries or match stepping.
        let isFindTargetedHere: Bool = isPaneSelected && boundThreadId == nil && state.isCodeThreadFindPresented
        let paneFindResult: CodeThreadFindResult = (isFindTargetedHere && interaction.activeFindThreadId == threadId)
            ? interaction.activeFindResult
            : .empty
        let paneFindQuery: String = isFindTargetedHere ? interaction.activeFindQuery : ""
        let paneActiveFindMatch: CodeThreadFindMatch? = {
            let matches = paneFindResult.matches
            guard !matches.isEmpty else { return nil }
            return matches[min(max(0, findMatchIndex), matches.count - 1)]
        }()
        let paneFindFocusToken: Int = (paneActiveFindMatch != nil) ? findFocusToken : 0
        let paneFindAlwaysCenter: Bool = (paneActiveFindMatch != nil) ? findFocusAlwaysCenter : true
        let hasTopBanner = (paneThread?.isEffectivelyArchived == true) || (box?.isSnoozed == true)
        let loader = fileLoader(for: paneThread, isLocal: box?.isLocal)
        let scrollKey = threadId ?? ""
        let isLoadingOlder = box?.isLoadingOlder ?? false
        let mediaRevision = box?.mediaRevision ?? 0
        let paneSubmitScrollTrigger = box?.submitScrollTrigger ?? interaction.draftSubmitScrollTrigger
        let paneOlderAnchor: MorphCodeOlderAnchorRequest? = {
            guard isPaneSelected, let req = olderAnchorRequest, req.threadId == threadId else { return nil }
            return req
        }()
        let paneQuoteJump: MorphCodeQuoteJumpRequest? = {
            guard isPaneSelected, let req = state.codeQuoteJumpRequest, req.threadId == threadId else { return nil }
            return req
        }()
        let macActiveCheck: (() -> Bool)? = isIsolatedMacPane ? { [weak box, boundThreadId, isActive] in
            if boundThreadId != nil {
                return isActive && (boundThreadId == threadId)
            }
            return box?.isSelected == true
        } : nil
        let savedScrollState = threadId.flatMap { state.codeScrollState(for: $0) }
        let resolvedScrollScope: MorphConversationScrollScope = paneThread?.isHiddenChild == true ? .codeSideChat : .codePrimary
        let paneModelOptions = modelOptions(forBox: box, threadId: threadId)
        let showsTurnTracker = resolvedScrollScope == .codePrimary && !isReadOnly
        let turnTrackerTopClearance: CGFloat = (hasTopBanner ? 60 : 18) + topInset
        let turnTrackerEntries: [CodeTurnTrackerEntry] = {
            guard showsTurnTracker else { return [] }
            let liveAnchorId: String? = paneRun?.pendingPrompt != nil ? paneRun.map { "pending-\($0.launchId)" } : nil
            let cacheKey = MorphCodeTurnTrackerEntryCache.Key(
                threadId: scrollKey,
                messagesRevision: messagesRevision,
                hidingMessageId: hidingMessageId,
                liveAnchorId: liveAnchorId,
                livePrompt: paneRun?.pendingPrompt,
                liveImageCount: paneRun?.pendingImages.count ?? 0,
                liveQuoteText: paneRun?.pendingQuotes.first?.text,
                isRunning: hasLiveRun,
                languageCode: MorphLocalization.activeCode
            )
            return MorphCodeTurnTrackerEntryCache.shared.entries(
                key: cacheKey,
                messages: { threadId.map { unobservedMessages(forThreadId: $0) } ?? [] },
                imageFallback: L("Image")
            )
        }()
        let liveReplyPreviewProvider: () -> String? = { [weak box, weak state, boundThreadId] in
            let run: CodeLiveRun? = box?.liveRun ?? (boundThreadId == nil ? state?.pendingDraftCodeRun : nil)
            guard let run else { return nil }
            let textParts = run.entries.compactMap { block -> String? in
                guard block.kind == "text", let text = block.content else { return nil }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            guard !textParts.isEmpty else { return nil }
            return textParts.joined(separator: "\n\n")
        }
        let historicalReplyPreviewProvider: (CodeTurnTrackerEntry) -> String? = { [weak state, threadId] entry in
            guard let state, let tid = threadId, let replyId = entry.replyMessageId else {
                return entry.replyPreview
            }
            return MorphCodeTurnTrackerEntryCache.shared.replyPreview(
                for: replyId,
                in: state.unobservedCodeMessages(for: tid)
            )
        }

        return MorphCodeThreadScrollView(
            threadId: scrollKey,
            isActive: isActive,
            scrollScope: resolvedScrollScope,
            isActiveCheck: macActiveCheck,
            topIndicatorInset: topInset,
            initialScrollState: savedScrollState,
            onSaveScrollState: { [weak state, threadId] scrollState in
                guard let state, let threadId else { return }
                state.saveCodeScrollState(scrollState, for: threadId)
            },
            onLiveScrollChange: { [weak state] scrolling in
                state?.isCodeScrolling = scrolling
            },
            messageIdsProvider: {
                guard let tid = threadId else { return [] }
                let raw = unobservedMessages(forThreadId: tid)
                if let hidingMessageId {
                    return raw.filter { $0.id != hidingMessageId }.map(\.id)
                }
                return raw.map(\.id)
            },
            firstMessageIdProvider: {
                guard let tid = threadId else { return nil }
                let raw = unobservedMessages(forThreadId: tid)
                if let hidingMessageId {
                    return raw.first(where: { $0.id != hidingMessageId })?.id
                }
                return raw.first?.id
            },
            submitScrollTrigger: paneSubmitScrollTrigger,
            activeFindMatch: paneActiveFindMatch,
            activeFindFocusToken: paneFindFocusToken,
            olderAnchorRequest: paneOlderAnchor,
            quoteJumpRequest: paneQuoteJump,
            onTapToClearQuoteHighlight: {
                guard Date().timeIntervalSince(state.codeQuoteJumpTriggeredAt) > 0.25 else { return }
                state.clearCodeQuoteJumpHighlight()
            },
            turnTrackerEnabled: showsTurnTracker,
            turnTrackerEntries: turnTrackerEntries,
            turnTrackerMessagesRevision: messagesRevision,
            turnTrackerTopClearance: turnTrackerTopClearance,
            hasMoreFromServer: hasMoreFromServer,
            isLoadingOlder: isLoadingOlder,
            liveReplyPreviewProvider: liveReplyPreviewProvider,
            historicalReplyPreviewProvider: historicalReplyPreviewProvider,
            onLoadOlderFromServer: { anchorMessageId in
                guard let tid = threadId else { return }
                Task {
                    await state.loadOlderCodeMessages(threadId: tid)
                    if let anchorMessageId {
                        olderAnchorRequest = MorphCodeOlderAnchorRequest(
                            threadId: tid,
                            messageId: anchorMessageId,
                            seq: (olderAnchorRequest?.seq ?? 0) + 1
                        )
                    }
                }
            }
        ) { visibleLimit, revealLocalOlder, expandLimitForServerLoad in
            let listKey = MorphCodeMessageListKey(
                threadId: threadId,
                messagesRevision: messagesRevision,
                visibleLimit: visibleLimit,
                hidingMessageId: hidingMessageId,
                hasLiveRun: hasLiveRun,
                runningRequestId: runningRequestId,
                runningRequestPending: runningRequestPending,
                hasMoreFromServer: hasMoreFromServer,
                isLoadingOlder: isLoadingOlder,
                isPlanMode: isPlanMode,
                hasPendingPlanApproval: hasPendingPlan,
                isCompactWidth: isCompactWidth,
                approvalSignature: approvalSignature,
                editingMessageId: paneEditingId,
                findQuery: paneFindQuery,
                activeFindMatchId: paneActiveFindMatch?.id,
                findFocusToken: paneFindFocusToken,
                findAlwaysCenter: paneFindAlwaysCenter,
                quoteJumpMessageId: paneQuoteJump?.messageId,
                quoteJumpSeq: paneQuoteJump?.seq ?? 0,
                scheduleCount: paneThread?.scheduleId != nil ? state.codeSchedules.count : 0,
                modelCatalogCount: paneModelOptions.count
            )
            // Use an eager `VStack` over the tail render window rather than `LazyVStack` to avoid bottom-anchored
            // variable-height layout jumps on macOS and iOS, while keeping cold opens capped to recent turns.
            VStack(alignment: .leading, spacing: 0) {
                MorphCodeMessageListView(key: listKey) {
                    conversationMessageList(
                        threadId: threadId,
                        box: box,
                        paneThread: paneThread,
                        paneApprovals: paneApprovals,
                        paneModelOptions: paneModelOptions,
                        visibleLimit: visibleLimit,
                        hidingMessageId: hidingMessageId,
                        hasLiveRun: hasLiveRun,
                        runningRequestId: runningRequestId,
                        runningRequestPending: runningRequestPending,
                        hasMoreFromServer: hasMoreFromServer,
                        isLoadingOlder: isLoadingOlder,
                        isPlanMode: isPlanMode,
                        hasPendingPlan: hasPendingPlan,
                        paneEditingId: paneEditingId,
                        paneFindResult: paneFindResult,
                        paneActiveFindMatch: paneActiveFindMatch,
                        paneFindFocusToken: paneFindFocusToken,
                        paneFindAlwaysCenter: paneFindAlwaysCenter,
                        paneQuoteJump: paneQuoteJump,
                        fileLoader: loader,
                        revealLocalOlder: revealLocalOlder,
                        expandLimitForServerLoad: expandLimitForServerLoad
                    )
                }
                .equatable()

                // Isolate live streaming deltas into a dedicated child observation scope so 30fps token updates
                // never wake or diff the historical message list above.
                MorphCodeObservationBoundary {
                    conversationLiveTail(
                        threadId: threadId,
                        box: box,
                        paneThread: paneThread,
                        paneModelOptions: paneModelOptions,
                        isActive: isActive,
                        isIsolatedMacPane: isIsolatedMacPane,
                        hidingMessageId: hidingMessageId,
                        fileLoader: loader
                    )
                }
            }
            .frame(maxWidth: Self.columnWidth, alignment: .leading)
            .padding(.horizontal, Self.horizontalPadding)
            .padding(.top, (hasTopBanner ? 60 : 18) + topInset)
            .padding(.bottom, 22)
            .frame(maxWidth: .infinity)
        }
        .environment(\.morphCodeMediaActive, isActive && (isIsolatedMacPane || isCodeWorkspaceVisible))
        .environment(\.morphCodeMediaRevision, mediaRevision)
        .environment(\.morphOpenFileLocation, openFileLocationAction(for: paneThread))
        .environment(\.morphQuoteSelection, quoteSelectionAction(for: paneThread))
        .environment(\.morphAskInSideChat, askInSideChatAction(for: paneThread))
        .environment(\.morphOpenLinkInMorph, openLinkInMorphAction)
        .overlay {
            MorphCodeObservationBoundary {
                // Short-circuit on `box.isSelected` so inactive warm panes never observe `codeMessagesByThread`,
                // `selectedCodeThreadId`, or `codeLoadingMessageThreadIds`.
                let isCurrentlyActive: Bool = {
                    if let box {
                        if isIsolatedMacPane {
                            return boundThreadId != nil ? (boundThreadId == threadId && isActive) : box.isSelected
                        }
                        return isActive
                    }
                    return isActive
                }()
                if isCurrentlyActive {
                    let _ = box?.messagesRevision
                    let rawEmpty = threadId.map { !state.hasUnobservedCodeMessages(for: $0) } ?? true
                    if rawEmpty {
                        let hasActiveRun = hasLiveRun
                        let presentation = syncPresentation(for: threadId, hasMessages: false, hasActiveRun: hasActiveRun)
                        Group {
                            switch presentation {
                            case .emptySyncing(let source):
                                threadEmptySyncState(source)
                                    .transition(.opacity)
                            case .emptyError(let source, let message):
                                if let thread = paneThread {
                                    threadEmptyErrorState(source: source, message: message, thread: thread)
                                        .transition(.opacity)
                                }
                            case .none, .inlineSyncing, .inlineError:
                                EmptyView()
                            }
                        }
                        .animation(AnymorphMotion.fast, value: presentation)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func conversationMessageList(
        threadId: String?,
        box: CodeThreadBox?,
        paneThread: CodeThread?,
        paneApprovals: [CodeApproval],
        paneModelOptions: [CodeModelOption],
        visibleLimit: Int,
        hidingMessageId: String?,
        hasLiveRun: Bool,
        runningRequestId: String?,
        runningRequestPending: Bool,
        hasMoreFromServer: Bool,
        isLoadingOlder: Bool,
        isPlanMode: Bool,
        hasPendingPlan: Bool,
        paneEditingId: String?,
        paneFindResult: CodeThreadFindResult,
        paneActiveFindMatch: CodeThreadFindMatch?,
        paneFindFocusToken: Int,
        paneFindAlwaysCenter: Bool,
        paneQuoteJump: MorphCodeQuoteJumpRequest?,
        fileLoader: @escaping (String) async -> Data?,
        revealLocalOlder: @escaping (String?) -> Void,
        expandLimitForServerLoad: @escaping () -> Void
    ) -> some View {
        let rawMessages: [CodeMessage] = threadId.map { unobservedMessages(forThreadId: $0) } ?? []
        let shown: [CodeMessage] = hidingMessageId == nil
            ? rawMessages
            : rawMessages.filter { $0.id != hidingMessageId }
        let window = CodeMessageRenderWindow.visibleSlice(from: shown, limit: visibleLimit)
        let visibleMessages = Array(window.visible)
        let hiddenLocalCount = window.hiddenCount
        let modelSwitches = CodeModelSwitch.switches(
            in: visibleMessages,
            options: paneModelOptions
        )
        // Branching leaves the source thread as it is, so it stays open while a turn runs, at the finished answers.
        let unfinishedIds = CodeBranchPoint.unfinishedMessageIds(
            in: rawMessages,
            isRunning: hasLiveRun,
            runningRequestId: runningRequestId,
            requestPending: runningRequestPending
        )
        let latestReplyId = shown.last(where: { $0.role == "assistant" })?.id
        let revertState = Self.computeRevertState(in: rawMessages)
        let approvalsById: [String: String] = {
            guard !paneApprovals.isEmpty else { return [:] }
            var map: [String: String] = [:]
            map.reserveCapacity(paneApprovals.count)
            for apr in paneApprovals {
                map[apr.id] = apr.status
            }
            return map
        }()
        if let thread = paneThread, hiddenLocalCount > 0 || hasMoreFromServer {
            olderMessagesButton(
                threadId: thread.id,
                firstMessageId: visibleMessages.first?.id,
                hiddenLocalCount: hiddenLocalCount,
                isLoadingOlder: isLoadingOlder,
                onRevealLocal: revealLocalOlder,
                onExpandForServer: expandLimitForServerLoad
            )
            .padding(.bottom, visibleMessages.isEmpty && !hasLiveRun ? 0 : 22)
        }
        ForEach(Array(visibleMessages.enumerated()), id: \.element.id) { localIndex, msg in
            let globalIndex = hiddenLocalCount + localIndex
            let previous = globalIndex > 0 ? shown[globalIndex - 1] : nil
            let isEditing = paneEditingId == msg.id
            let rowFindState = paneFindResult.stateForMessage(
                msg.id,
                activeMatch: paneActiveFindMatch,
                focusToken: paneFindFocusToken,
                alwaysCenter: paneFindAlwaysCenter
            )
            let rowQuoteJumpTarget: CodeMessageQuoteJumpTarget? = {
                guard let jump = paneQuoteJump,
                      jump.messageId == msg.id,
                      let location = jump.location else { return nil }
                return CodeMessageQuoteJumpTarget(location: location, seq: jump.seq)
            }()
            let scheduleTitle = msg.scheduleId.map { id in
                state.codeSchedule(id: id)?.title ?? L("Scheduled Task")
            }
            let rowApprovalIds: [String] = (msg.blocks ?? []).compactMap { blk in
                blk.kind == "local_approval" ? (blk.approvalId ?? blk.id) : nil
            }
            let rowApprovalStates: [String] = rowApprovalIds.map { id in
                "\(id):\(approvalsById[id] ?? "")"
            }
            let canPotentiallyRevertReply = !isReadOnly
                && msg.role != "user" && msg.role != "system"
                && msg.checkpointId != nil
                && !revertState.revertedReplyIds.contains(msg.id)
            let canPotentiallyUndoSystemRevert = !isReadOnly
                && msg.role == "system"
                && revertState.standingNoteIds.contains(msg.id)
            let isLatestReply = msg.id == latestReplyId
            let rowKey = MorphCodeMessageRowKey(
                fingerprint: CodeMessageFingerprint(msg),
                previousCreatedAt: previous?.createdAt,
                isLatestReply: isLatestReply,
                isEditing: isEditing,
                findState: rowFindState,
                quoteJumpTarget: rowQuoteJumpTarget,
                canBranch: !isReadOnly && !unfinishedIds.contains(msg.id),
                canRevertEligible: canPotentiallyRevertReply || canPotentiallyUndoSystemRevert,
                isPlanMode: isPlanMode,
                hasPendingPlanApproval: isLatestReply ? hasPendingPlan : false,
                isCompactWidth: isCompactWidth,
                approvalStates: rowApprovalStates,
                scheduleTitle: scheduleTitle
            )
            VStack(alignment: .leading, spacing: 22) {
                if let change = modelSwitches[msg.id] {
                    CodeModelSwitchDividerView(change: change)
                }
                MorphCodeMessageRowView(key: rowKey) {
                    messageRow(
                        msg,
                        previous: previous,
                        isLatestReply: isLatestReply,
                        box: box,
                        thread: paneThread,
                        paneModelOptions: paneModelOptions,
                        scheduleTitle: scheduleTitle,
                        canBranch: !isReadOnly && !unfinishedIds.contains(msg.id),
                        canPotentiallyRevertReply: canPotentiallyRevertReply,
                        canPotentiallyUndoSystemRevert: canPotentiallyUndoSystemRevert,
                        findState: rowFindState,
                        quoteJumpTarget: rowQuoteJumpTarget,
                        fileLoader: fileLoader
                    )
                }
                .equatable()
            }
            // Accept the column proposal even if a descendant has a larger intrinsic width. A single
            // oversized row must not widen the scroll content and recenter every other message.
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .background(alignment: .topLeading) {
                if msg.role == "user" {
                    MorphMacTurnAnchorBridge(turnId: msg.id)
                }
            }
            .padding(.top, localIndex == 0 ? 0 : 22)
            .id(msg.id)
        }
    }

    @ViewBuilder
    private func conversationLiveTail(
        threadId: String?,
        box: CodeThreadBox?,
        paneThread: CodeThread?,
        paneModelOptions: [CodeModelOption],
        isActive: Bool,
        isIsolatedMacPane: Bool = false,
        hidingMessageId: String?,
        fileLoader: @escaping (String) async -> Data?
    ) -> some View {
        let paneRun: CodeLiveRun? = {
            if let box {
                return box.liveRun
            }
            return boundThreadId == nil ? state.pendingDraftCodeRun : nil
        }()
        let pendingQuestions = box?.pendingQuestions ?? []
        let hasAnyTailContent = paneRun != nil || (paneThread != nil && !pendingQuestions.isEmpty)
        // Short-circuit BEFORE reading `isSelected` so idle warm macOS panes never observe thread switches.
        if hasAnyTailContent {
            let isPaneActive: Bool = {
                if let box, isIsolatedMacPane {
                    return boundThreadId != nil ? (boundThreadId == threadId && isActive) : box.isSelected
                }
                return isActive
            }()
            if isPaneActive {
                let _ = box?.messagesRevision
                let hasVisibleStoredMessages: Bool = {
                    guard let tid = threadId else { return false }
                    if hidingMessageId == nil {
                        return state.hasUnobservedCodeMessages(for: tid)
                    }
                    return unobservedMessages(forThreadId: tid).contains { $0.id != hidingMessageId }
                }()
                // Keep the live-turn container mounted (with zero spacing when idle) so
                // `.transition(.morphSubmitRise)` animates cleanly when `paneRun?.launchId` appears.
                VStack(alignment: .leading, spacing: 22) {
                    if let run = paneRun {
                        if let prompt = run.pendingPrompt {
                            if let model = run.pendingModel, let effort = run.pendingEffort {
                                let shownForSwitch: [CodeMessage] = {
                                    guard let tid = threadId else { return [] }
                                    let raw = unobservedMessages(forThreadId: tid)
                                    return hidingMessageId == nil ? raw : raw.filter { $0.id != hidingMessageId }
                                }()
                                if let change = CodeModelSwitch.pending(
                                    after: shownForSwitch,
                                    model: model,
                                    effort: effort,
                                    options: paneModelOptions
                                ) {
                                    CodeModelSwitchDividerView(change: change)
                                        .transition(.opacity)
                                }
                            }
                            CodeHoverActions {
                                userPromptCard(
                                    prompt,
                                    attachedImages: run.pendingImages,
                                    quotes: run.pendingQuotes,
                                    threadId: run.threadId.isEmpty ? nil : run.threadId,
                                    isLive: true,
                                    fileLoader: fileLoader
                                )
                            } actions: {
                                lucideActionButton(.copy, label: L("Copy")) {
                                    copyText(prompt)
                                }
                            }
                            .transition(.morphSubmitRise(distance: reduceMotion ? 0 : 16))
                            .background(alignment: .topLeading) {
                                MorphMacTurnAnchorBridge(turnId: "pending-\(run.launchId)")
                            }
                            .id("pending-\(run.launchId)")
                        }
                        CodeLiveTurnView(
                            run: run,
                            modelOptions: paneModelOptions,
                            imageLoader: fileLoader,
                            onTapImage: { title, data in
                                openLightboxIfActive(
                                    title: title,
                                    data: data,
                                    thread: paneThread,
                                    threadId: run.threadId.isEmpty ? nil : run.threadId,
                                    isLive: true
                                )
                            },
                            onTapImageSource: { title, data, source, blockId in
                                openLightboxIfActive(
                                    title: title,
                                    data: data,
                                    source: source,
                                    thread: paneThread,
                                    threadId: run.threadId.isEmpty ? nil : run.threadId,
                                    blockId: blockId,
                                    isLive: true
                                )
                            }
                        ) {
                            Task { await state.cancelCodeTurn(threadId: run.threadId) }
                        } onSubmitSecret: { block, value in
                            await submitSecretRequest(block: block, value: value, threadId: run.threadId)
                        } onDeclineSecret: { block in
                            await declineSecretRequest(block: block, threadId: run.threadId)
                        } userInput: { block in
                            userPromptCard(
                                block.content ?? "",
                                imageBlocks: block.images ?? [],
                                quotes: block.quotedPassages,
                                threadId: run.threadId.isEmpty ? nil : run.threadId,
                                isLive: true,
                                fileLoader: fileLoader
                            )
                        } approvalCard: { approval in
                            liveApprovalCard(approval, fileLoader: fileLoader)
                        } questionCard: { question in
                            CodeQuestionCard(question: question) { action, answers, attachments in
                                await state.answerCodeQuestion(
                                    id: question.id,
                                    action: action,
                                    answers: answers,
                                    threadId: run.threadId,
                                    attachments: attachments
                                )
                            }
                        }
                        .transition(.morphSubmitRise(distance: reduceMotion ? 0 : 12))
                        .id("live-\(run.launchId)")
                    } else if let thread = paneThread {
                        if let question = pendingQuestions.first {
                            CodeQuestionCard(question: question) { action, answers, attachments in
                                await state.answerCodeQuestion(
                                    id: question.id,
                                    action: action,
                                    answers: answers,
                                    threadId: thread.id,
                                    attachments: attachments
                                )
                            }
                        }
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .padding(.top, !hasVisibleStoredMessages ? 0 : 22)
                .animation(reduceMotion ? AnymorphMotion.fast : AnymorphMotion.submit, value: paneRun?.launchId)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if isIsolatedMacPane { liveTailHeightBox.height = height }
                }
            } else if isIsolatedMacPane {
                // Stop rendering inactive streams without shrinking the document. Otherwise
                // AppKit clamps the clip view upward, losing the reader's position on return.
                Color.clear.frame(height: liveTailHeightBox.height)
            }
        }
    }

    /// Centered sync state shown in an empty thread canvas so opening an uncached remote thread never shows a blank screen.
    private func threadEmptySyncState(_ source: CodeThreadSyncSource) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                MorphSyncIcon(size: 13, color: AnymorphColor.fgSecondary)
                MorphShimmerText(source.emptySyncTitle, scale: .callout, weight: .emphasis)
            }
            Text(source.emptySyncSubtitle)
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 24)
        .padding(.top, topInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(source.emptySyncTitle) \(source.emptySyncSubtitle)")
    }

    /// Centered retry state shown when an uncached thread fails to sync.
    private func threadEmptyErrorState(source: CodeThreadSyncSource, message: String, thread: CodeThread) -> some View {
        VStack(spacing: 10) {
            Image(systemName: source == .cloud ? "icloud.slash" : "exclamationmark.triangle")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(AnymorphColor.fgTertiary)
            Text(source.emptyErrorTitle)
                .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgSecondary)
            Text(message)
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .frame(maxWidth: 360)
            Button(L("Retry")) {
                Task { await state.retryCodeThreadSync(threadId: thread.id) }
            }
            .morphPill(.secondary)
            .padding(.top, 2)
        }
        .padding(.horizontal, 24)
        .padding(.top, topInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Loads older messages: reveals buffered in-memory history in 0ms first, then fetches older pages from the
    /// bridge/server once the local buffer is exhausted, anchoring scroll position to the prior top row.
    private func olderMessagesButton(
        threadId: String,
        firstMessageId: String?,
        hiddenLocalCount: Int,
        isLoadingOlder: Bool,
        onRevealLocal: @escaping (String?) -> Void,
        onExpandForServer: @escaping () -> Void
    ) -> some View {
        HStack {
            Spacer()
            if hiddenLocalCount == 0 && isLoadingOlder {
                ProgressView().controlSize(.small)
            } else {
                Button(hiddenLocalCount > 0 ? L("Show %@ Earlier Messages", hiddenLocalCount) : L("Load Older Messages")) {
                    if hiddenLocalCount > 0 {
                        onRevealLocal(firstMessageId)
                    } else {
                        Task {
                            onExpandForServer()
                            await state.loadOlderCodeMessages(threadId: threadId)
                            if let firstMessageId {
                                olderAnchorRequest = MorphCodeOlderAnchorRequest(
                                    threadId: threadId,
                                    messageId: firstMessageId,
                                    seq: (olderAnchorRequest?.seq ?? 0) + 1
                                )
                            }
                        }
                    }
                }
                .morphPill(.secondary)
            }
            Spacer()
        }
        .frame(height: 30)
    }

    @ViewBuilder
    private func liveApprovalCard(_ apr: CodeApproval, fileLoader: @escaping (String) async -> Data?) -> some View {
        if apr.actionKind == "plan_approval" {
            planApprovalCard(apr, fileLoader: fileLoader)
        } else {
            let block = CodeTurnBlock(
                id: "live-apr-\(apr.id)",
                kind: "local_approval",
                title: apr.title,
                content: apr.summary.isEmpty ? apr.payload : apr.summary,
                status: apr.status,
                approvalId: apr.id,
                actionKind: apr.actionKind,
                allowThreadAllowed: apr.allowThreadAllowed
            )
            toolApprovalCard(block, approval: apr, threadId: apr.threadId)
        }
    }

    /// Whether the thread has a plan from Plan mode waiting for approval, which then owns the plan's actions.
    private func hasPendingPlanApproval(threadId: String) -> Bool {
        let box = state.codeThreadBox(for: threadId)
        if box.liveRun?.approval?.actionKind == "plan_approval" {
            return true
        }
        return box.approvals.contains {
            $0.actionKind == "plan_approval" && $0.status == "pending"
        }
    }

    /// A plan waiting for approval: its Markdown, then implementing it in the chosen way or asking for changes.
    private func planApprovalCard(_ apr: CodeApproval, fileLoader: @escaping (String) async -> Data?) -> some View {
        CodePlanApprovalCard(approval: apr, imageLoader: fileLoader) { decision in
            Task {
                switch decision {
                case .implement(let accessMode, let clearContext):
                    bumpSubmitScrollTrigger(for: apr.threadId)
                    boundAccessMode = accessMode
                    await state.decideCodePlanApproval(
                        id: apr.id,
                        threadId: apr.threadId,
                        approve: true,
                        targetAccessMode: accessMode,
                        clearContext: clearContext
                    )
                case .revise(let reason):
                    await state.decideCodePlanApproval(
                        id: apr.id,
                        threadId: apr.threadId,
                        approve: false,
                        revisionReason: reason
                    )
                }
            }
        }
        .id("plan-apr-\(apr.id)-\(apr.status)")
    }

    /// Active pending tool approval for keyboard `⏎` / `Esc` approval shortcuts.
    private func activePendingApproval(for threadId: String) -> CodeApproval? {
        if let liveApr = activeRun?.approval, liveApr.status == "pending", liveApr.actionKind != "plan_approval" {
            return liveApr
        }
        return state.codeApprovalsByThread[threadId]?.first(where: { $0.status == "pending" && $0.actionKind != "plan_approval" })
    }

    private var isWorkspaceShortcutTarget: Bool {
        boundThreadId != nil || state.codeDestination == .threads
    }

    private func hasPendingQuestion(for threadId: String) -> Bool {
        activeRun?.question != nil || !(state.pendingCodeQuestionsByThread[threadId]?.isEmpty ?? true)
    }

    private func decidePendingApprovalFromEmptyComposer(decision: String) -> Bool {
        guard isWorkspaceShortcutTarget,
              feedbackApprovalId == nil,
              !isDictating,
              composerInput.chips.isEmpty,
              !composerText.hasNonWhitespaceContent,
              composerAttachments.isEmpty,
              composerQuotes.isEmpty,
              composerReferences.isEmpty,
              let threadId = activeThread?.id,
              let pending = activePendingApproval(for: threadId),
              !hasPendingQuestion(for: threadId) else {
            return false
        }
        guard !MorphOverlayKeyState.shared.isActive, !MorphDropdownStack.shared.isOpen else {
            return false
        }
        Task { await state.decideCodeApproval(id: pending.id, decision: decision, threadId: threadId) }
        return true
    }

    /// Handles `⏎` (approve once) and `Esc` (decline) when no text input, terminal, web preview, modal, or dropdown
    /// has focus in this workspace's window.
    private func handleUnfocusedApprovalKey(_ event: NSEvent) -> NSEvent? {
        guard let window = hostWindowBox.window, event.window === window else { return event }
        let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
        guard flags.isEmpty else { return event }
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        let isEscape = event.keyCode == 53
        guard isReturn || isEscape else { return event }
        guard isWorkspaceShortcutTarget,
              window.attachedSheet == nil,
              !MorphOverlayKeyState.shared.isActive,
              !MorphDropdownStack.shared.isOpen,
              !state.isSettingsPresented,
              !state.isCommandPalettePresented,
              !state.isCodeArchivePresented,
              !state.isCLISessionImportSheetPresented,
              !state.isCodeThreadFindPresented,
              state.codeThreadPendingRename == nil,
              state.codeThreadPendingDelete == nil,
              state.codeThreadPendingDelegate == nil,
              feedbackApprovalId == nil,
              editingQueueItemId == nil,
              editingMessageId == nil,
              openedFile == nil,
              lightboxImage == nil,
              !voiceDictator.isActive else {
            return event
        }
        if let responder = window.firstResponder {
            if responder is NSText || responder is NSTextField || responder is WKWebView {
                return event
            }
            var ancestor = (responder as? NSView)
            while let current = ancestor {
                if current is WKWebView { return event }
                ancestor = current.superview
            }
        }
        guard let threadId = activeThread?.id,
              let pending = activePendingApproval(for: threadId),
              !hasPendingQuestion(for: threadId) else {
            return event
        }
        let decision = isReturn ? "allow_once" : "denied"
        Task { await state.decideCodeApproval(id: pending.id, decision: decision, threadId: threadId) }
        return nil
    }

    /// Codex-style empty state hero; shares the persistent composer dock on the outer container so
    /// submitting the first prompt never remounts or flashes the composer.
    private var emptyState: some View {
        emptyStateContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyStateContent: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            VStack(spacing: 18) {
                MorphMascotView(
                    state: .idle,
                    size: 64,
                    tightCrop: true,
                    tracksPointer: true
                )
                Text(L("What shall we build?__v2"))
                    .anymorphText(.title, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, topInset)
            .padding(.horizontal, 24)
            Spacer(minLength: 24)
        }
    }

    // MARK: - Turn Rows (Codex / Antigravity Style)

    @ViewBuilder
    private func messageRow(
        _ msg: CodeMessage,
        previous: CodeMessage?,
        isLatestReply: Bool,
        box: CodeThreadBox?,
        thread: CodeThread?,
        paneModelOptions: [CodeModelOption],
        scheduleTitle: String?,
        canBranch: Bool,
        canPotentiallyRevertReply: Bool,
        canPotentiallyUndoSystemRevert: Bool,
        findState: CodeMessageFindState?,
        quoteJumpTarget: CodeMessageQuoteJumpTarget?,
        fileLoader: @escaping (String) async -> Data?
    ) -> some View {
        switch msg.role {
        case "user":
            if editingMessageId == msg.id {
                promptEditor(msg, box: box)
            } else {
                userMessageRow(
                    msg,
                    box: box,
                    scheduleTitle: scheduleTitle,
                    findState: findState,
                    fileLoader: fileLoader
                )
            }
        case "system":
            if msg.isCompactionMarker {
                CodeCompactionDividerView(meta: msg.compaction)
            } else {
                systemNoteRow(
                    msg,
                    box: box,
                    canPotentiallyUndoRevert: canPotentiallyUndoSystemRevert,
                    findState: findState
                )
            }
        default:
            assistantTurn(
                msg,
                previous: previous,
                isLatest: isLatestReply,
                box: box,
                thread: thread,
                paneModelOptions: paneModelOptions,
                canBranch: canBranch,
                canPotentiallyRevert: canPotentiallyRevertReply,
                findState: findState,
                quoteJumpTarget: quoteJumpTarget,
                fileLoader: fileLoader
            )
        }
    }

    /// A stored request with Codex's quiet icons under it: copy, and edit while no turn runs. A phone reaches
    /// them by holding the request.
    private func userMessageRow(
        _ msg: CodeMessage,
        box: CodeThreadBox?,
        scheduleTitle: String?,
        findState: CodeMessageFindState?,
        fileLoader: @escaping (String) async -> Data?
    ) -> some View {
        let userImages = (msg.blocks ?? []).filter { $0.kind == "image" || $0.artifactKind == "image" }
        // A scheduled task posts its prompt as the member would; the line above it names the task.
        let scheduledBy = scheduleTitle ?? msg.scheduleId.map { id in state.codeSchedule(id: id)?.title ?? L("Scheduled Task") }
        let findRanges = findState?.userPromptRanges ?? []
        return CodeHoverActions {
            userPromptCard(
                msg.content,
                imageBlocks: userImages,
                quotes: msg.quotes,
                references: msg.references ?? [],
                threadId: msg.threadId,
                messageId: msg.id,
                scheduledBy: scheduledBy,
                findRanges: findRanges,
                findFocusToken: findRanges.contains(where: \.isActive) ? (findState?.focusToken ?? 0) : 0,
                findAlwaysCenter: findState?.alwaysCenter ?? true,
                findAnchorId: CodeThreadFindAnchor.userPrompt(messageId: msg.id),
                fileLoader: fileLoader
            )
        } actions: {
            copyButton(msg)
            MorphCodeEditButtonScope(box: box, isReadOnly: isReadOnly) {
                startEditing(msg)
            }
        }
        .contextMenu {
            Button(L("Copy")) { copyText(msg.content) }
            MorphCodeEditMenuButton(box: box, isReadOnly: isReadOnly) {
                startEditing(msg)
            }
        }
    }

    private func startEditing(_ msg: CodeMessage) {
        interaction.editingThreadId = msg.threadId
        editingMessageId = msg.id
    }

    /// A request opened for editing in place. Owns its own draft state inside `MorphCodePromptEditorView` so
    /// typing never invalidates the rest of the conversation.
    private func promptEditor(_ msg: CodeMessage, box: CodeThreadBox?) -> some View {
        MorphCodePromptEditorView(
            message: msg,
            changedFiles: filesChanged(from: msg),
            box: box,
            isReadOnly: isReadOnly,
            isCompactWidth: isCompactWidth,
            onCancel: { editingMessageId = nil },
            onResend: { prompt, quotes, restore in
                editingMessageId = nil
                Task { await state.editCodeMessage(threadId: msg.threadId, messageId: msg.id, prompt: prompt, quotes: quotes, restoreFiles: restore) }
            }
        )
    }

    /// How many files the turns after a request changed, which editing it can put back.
    private func filesChanged(from request: CodeMessage) -> Int {
        let threadMsgs = messages(forThreadId: request.threadId)
        guard let start = threadMsgs.firstIndex(where: { $0.id == request.id }) else { return 0 }
        let paths = threadMsgs[start...].filter { $0.role == "assistant" }.flatMap { $0.fileChanges ?? [] }.map(\.path)
        return Set(paths).count
    }

    /// A revert's note: a quiet line in the conversation, with the way back while the revert stands.
    private func systemNoteRow(
        _ note: CodeMessage,
        box: CodeThreadBox?,
        canPotentiallyUndoRevert: Bool,
        findState: CodeMessageFindState?
    ) -> some View {
        let ranges = findState?.systemNoteRanges ?? []
        return HStack(spacing: 8) {
            MorphLucideIcon(.undo, size: 12)
                .foregroundStyle(AnymorphColor.fgTertiary)
                .frame(width: 14)
            Group {
                if ranges.isEmpty {
                    Text(note.content)
                } else {
                    Text(MorphFindTextHighlight.highlighted(note.content, ranges: ranges))
                }
            }
            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .background {
                if ranges.contains(where: \.isActive), let findState, findState.focusToken > 0 {
                    MorphFindScrollProbe(focusToken: findState.focusToken, alwaysCenter: findState.alwaysCenter)
                }
            }
            if canPotentiallyUndoRevert {
                MorphCodeReapplyButtonScope(box: box) {
                    Task { await state.revertCodeTurn(threadId: note.threadId, messageId: note.id) }
                }
            }
            Spacer(minLength: 0)
        }
    }

    /// Precomputes standing revert notes and reverted reply ids in a single O(M) pass instead of scanning per row.
    private static func computeRevertState(
        in threadMsgs: [CodeMessage]
    ) -> (standingNoteIds: Set<String>, revertedReplyIds: Set<String>) {
        var revertTargets = Set<String>()
        var roleById: [String: String] = [:]
        roleById.reserveCapacity(threadMsgs.count)
        for m in threadMsgs {
            roleById[m.id] = m.role
            if let target = m.revertOf {
                revertTargets.insert(target)
            }
        }
        var standingNotes = Set<String>()
        var revertedReplies = Set<String>()
        for note in threadMsgs {
            guard note.checkpointId != nil,
                  let target = note.revertOf,
                  roleById[target] != "system",
                  !revertTargets.contains(note.id) else { continue }
            standingNotes.insert(note.id)
            revertedReplies.insert(target)
        }
        return (standingNotes, revertedReplies)
    }

    /// The member's prompt: a subtle rounded surface on the right, as in Codex. A scheduled run's prompt carries its
    /// task's name above it.
    private func userPromptCard(
        _ text: String,
        attachedImages: [CodeImageAttachment] = [],
        imageBlocks: [CodeTurnBlock] = [],
        quotes: [CodeQuote] = [],
        references: [CodeContextReference] = [],
        threadId: String? = nil,
        messageId: String? = nil,
        isLive: Bool = false,
        scheduledBy: String? = nil,
        findRanges: [CodeFindRange] = [],
        findFocusToken: Int = 0,
        findAlwaysCenter: Bool = true,
        findAnchorId: String? = nil,
        fileLoader: @escaping (String) async -> Data?
    ) -> some View {
        VStack(alignment: .trailing, spacing: 8) {
            if let scheduledBy {
                HStack(spacing: 5) {
                    Image(systemName: "clock")
                        .font(.system(size: 10, weight: .regular))
                    Text(L("Scheduled Run · %@", scheduledBy))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(1)
                }
                .foregroundStyle(AnymorphColor.fgTertiary)
            }
            if !attachedImages.isEmpty {
                MorphFlowLayout(spacing: 8, lineSpacing: 8, alignment: .trailing) {
                    ForEach(attachedImages) { img in
                        if let b64 = img.dataBase64, !b64.isEmpty {
                            let attachmentId = img.id
                            MorphInlineImageView(
                                source: img.name,
                                alt: "",
                                maxHeight: 140,
                                maxWidth: 200,
                                loader: { _ in
                                    await CodeAttachmentDataCache.decode(id: attachmentId, base64: b64)
                                },
                                onTap: { title, d in
                                    openLightboxIfActive(
                                        title: title,
                                        data: d,
                                        threadId: threadId,
                                        messageId: messageId,
                                        attachmentId: attachmentId,
                                        isLive: isLive
                                    )
                                }
                            )
                        }
                    }
                }
            } else if !imageBlocks.isEmpty {
                MorphFlowLayout(spacing: 8, lineSpacing: 8, alignment: .trailing) {
                    ForEach(imageBlocks) { blk in
                        if let src = blk.imageUrl ?? blk.filePath {
                            MorphInlineImageView(
                                source: src,
                                alt: "",
                                maxHeight: 140,
                                maxWidth: 200,
                                loader: fileLoader,
                                onTap: { title, d in
                                    openLightboxIfActive(
                                        title: blk.title ?? title,
                                        data: d,
                                        source: src,
                                        threadId: threadId,
                                        messageId: messageId,
                                        blockId: blk.id,
                                        isLive: isLive
                                    )
                                }
                            )
                        }
                    }
                }
            }
            if !quotes.isEmpty {
                let appState = state
                MorphSentQuoteCards(quotes: quotes, onOpenSource: threadId.map { threadId in
                    { quote in appState.jumpToQuotedCodeMessage(threadId: threadId, quote: quote) }
                })
            }
            if !references.isEmpty {
                CodeMessageReferencesStrip(references: references) { ref in
                    openContextReference(ref)
                }
            }
            // A picture sent on its own has no words to put in a bubble.
            if !text.isEmpty {
                CodeRequestBubble(
                    text: text,
                    findRanges: findRanges,
                    findFocusToken: findFocusToken,
                    findAlwaysCenter: findAlwaysCenter
                )
                .equatable()
            }
        }
        .frame(maxWidth: 660, alignment: .trailing)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 60)
    }

    /// A finished turn in Codex's order: the messages the member sent while it ran, the folded work log, the
    /// Markdown answer with its inline images, cards for images, documents, browser live views and approvals
    /// still waiting. Secondary actions appear on hover or focus on Mac and stay visible on touch.
    private func assistantTurn(
        _ msg: CodeMessage,
        previous: CodeMessage?,
        isLatest: Bool,
        box: CodeThreadBox?,
        thread: CodeThread?,
        paneModelOptions: [CodeModelOption],
        canBranch: Bool,
        canPotentiallyRevert: Bool,
        findState: CodeMessageFindState?,
        quoteJumpTarget: CodeMessageQuoteJumpTarget?,
        fileLoader: @escaping (String) async -> Data?
    ) -> some View {
        let blocks = msg.blocks ?? []
        let threadModelOptions = paneModelOptions
        let hasMidTurnControls = blocks.contains { $0.kind == "user_input" || $0.kind == "model_switch" }
        // Messages sent into the turn and mid-turn model switches stay visible in the conversation in order,
        // so folding the work log never hides them.
        let topLevelMidTurnBlocks: [CodeTurnBlock] = hasMidTurnControls
            ? blocks.filter { block in
                (block.kind == "user_input" && block.isUserInputShown)
                    || (block.kind == "model_switch" && block.modelSwitch != nil)
            }
            : []
        let derived: CodeTurnDerived
        if hasMidTurnControls {
            let firstWorkIndex = blocks.firstIndex(where: { $0.isStep || ($0.kind == "text" && !($0.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) })
            // Keep model_switch inside the expanded work log only when real work occurred before it so it separates
            // previous-model steps from new-model steps without duplicating a leading divider.
            let workLogBlocks = blocks.enumerated().compactMap { index, block -> CodeTurnBlock? in
                if block.kind == "user_input" { return nil }
                if block.kind == "model_switch" {
                    guard let firstWorkIndex, index > firstWorkIndex else { return nil }
                }
                return block
            }
            derived = CodeTurnDerivedCache.shared.derived(
                messageId: "\(msg.id)#worklog",
                blocks: workLogBlocks,
                answer: msg.content,
                languageCode: MorphLocalization.activeCode
            )
        } else {
            derived = CodeTurnDerivedCache.shared.derived(
                for: msg,
                languageCode: MorphLocalization.activeCode
            )
        }
        let workItems = derived.workItems
        var preExtractedImageTargets: Set<String>? = nil
        let cardBlocks = blocks.filter { blk in
            if blk.kind == "local_approval" {
                let approvals = (box ?? thread.map { state.codeThreadBox(for: $0.id) })?.approvals ?? []
                return CodeTurnSummary.showsApprovalCard(blk, approvals: approvals)
            }
            guard blk.kind == "artifact"
                || blk.kind == "image"
                || blk.kind == "browser_live_view"
                || blk.kind == "html_preview"
                || blk.kind == "secret_request" else {
                return false
            }
            // Avoid rendering the same workspace image twice when Markdown already embeds it via ![...](...) or <img>.
            if CodeTurnImageSupport.isImageBlock(blk) {
                let targets: Set<String>
                if let existing = preExtractedImageTargets {
                    targets = existing
                } else {
                    let extracted = Set(CodeTurnImageSupport.extractMarkdownImageTargets(from: msg.content))
                    preExtractedImageTargets = extracted
                    targets = extracted
                }
                if CodeTurnImageSupport.isImageBlockEmbedded(
                    in: targets,
                    filePath: blk.filePath,
                    imageUrl: blk.imageUrl ?? blk.artifactId.map { "/v1/code/artifacts/\($0)/content" },
                    sourceUrl: blk.sourceUrl
                ) {
                    return false
                }
            }
            return true
        }

        let turn = VStack(alignment: .leading, spacing: 12) {
            ForEach(topLevelMidTurnBlocks) { block in
                if block.kind == "model_switch",
                   let change = CodeModelSwitch.fromBlock(block.modelSwitch, options: threadModelOptions) {
                    CodeModelSwitchDividerView(change: change)
                } else if block.kind == "user_input" {
                    let midRanges = findState?.midTurnUserInputRanges(blockId: block.id) ?? []
                    userPromptCard(
                        block.content ?? "",
                        imageBlocks: block.images ?? [],
                        quotes: block.quotedPassages,
                        threadId: msg.threadId,
                        messageId: msg.id,
                        findRanges: midRanges,
                        findFocusToken: midRanges.contains(where: \.isActive) ? (findState?.focusToken ?? 0) : 0,
                        findAlwaysCenter: findState?.alwaysCenter ?? true,
                        findAnchorId: CodeThreadFindAnchor.midTurnUserInput(messageId: msg.id, blockId: block.id),
                        fileLoader: fileLoader
                    )
                }
            }

            let elapsedSeconds = turnSeconds(msg, previous: previous)
            let isStoppedOrFailed = msg.isInterruptedTurn
            let hasActionWork = workItems.contains {
                if case .thinking = $0 { return false }
                return true
            }
            let showsWorkedRow = hasActionWork || (!isStoppedOrFailed && (elapsedSeconds ?? 0) > 0)
            let hasAnswerText = !msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if showsWorkedRow {
                let noteQuoteTarget: CodeMessageQuoteJumpTarget? = {
                    guard case .note = quoteJumpTarget?.location.container else { return nil }
                    return quoteJumpTarget
                }()
                CodeWorkedRow(
                    seconds: elapsedSeconds,
                    items: workItems,
                    derived: derived,
                    modelOptions: threadModelOptions,
                    messageId: msg.id,
                    quoteJumpTarget: noteQuoteTarget,
                    imageLoader: fileLoader,
                    onTapImage: { title, data in
                        openLightboxIfActive(title: title, data: data, thread: thread, threadId: thread?.id, messageId: msg.id)
                    },
                    onTapImageSource: { title, data, source, blockId in
                        openLightboxIfActive(
                            title: title,
                            data: data,
                            source: source,
                            thread: thread,
                            threadId: thread?.id,
                            messageId: msg.id,
                            blockId: blockId
                        )
                    }
                )
                    .equatable()
                    .environment(\.morphQuoteSource, MorphQuoteSource(messageId: msg.id, kind: CodeQuote.SourceKind.note))
                if hasAnswerText {
                    Rectangle()
                        .fill(AnymorphColor.strokeLight)
                        .frame(height: 1)
                }
            }

            if hasAnswerText {
                let answerQuoteTarget: CodeMessageQuoteJumpTarget? = (quoteJumpTarget?.location.container == .answer)
                    ? quoteJumpTarget
                    : nil
                let imageHints = CodeAssistantTurnMemoCache.shared.markdownImageHints(for: msg)
                answerText(
                    msg.content,
                    messageId: msg.id,
                    thread: thread,
                    imageHints: imageHints,
                    findState: findState,
                    quoteJumpTarget: answerQuoteTarget,
                    fileLoader: fileLoader
                )
                    .environment(\.morphQuoteSource, MorphQuoteSource(messageId: msg.id, kind: CodeQuote.SourceKind.answer))
            }

            if isLatest,
               !isReadOnly,
               let thread,
               // A side chat runs in Plan mode only to stay read-only; its answers are no plans to implement.
               !thread.isSideChat,
               thread.accessMode == .plan || msg.accessMode == .plan,
               hasAnswerText,
               !msg.isInterruptedTurn {
                MorphCodePlanReviewBarScope(box: box) {
                    if !hasPendingPlanApproval(threadId: thread.id) {
                        planReviewBar(msg, thread: thread)
                    }
                }
            }

            if !cardBlocks.isEmpty {
                let cardGroups = CodeTurnImageSupport.groupCardBlocks(cardBlocks)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(cardGroups) { group in
                        switch group {
                        case .images(let imageBlocks):
                            MorphFlowLayout(spacing: 8, lineSpacing: 10) {
                                ForEach(imageBlocks) { block in
                                    if let src = CodeTurnImageSupport.imageSource(for: block) {
                                        let knownSize: CGSize? = {
                                            guard let w = block.imageWidth, let h = block.imageHeight, w > 0, h > 0 else { return nil }
                                            return CGSize(width: CGFloat(w), height: CGFloat(h))
                                        }()
                                        MorphInlineImageView(
                                            source: src,
                                            alt: "",
                                            maxHeight: imageBlocks.count > 1
                                                ? MorphInlineImageView.groupedMaxHeight
                                                : MorphInlineImageView.singleMaxHeight,
                                            knownSize: knownSize,
                                            loader: fileLoader,
                                            onTap: { title, data in
                                                openLightboxIfActive(
                                                    title: block.title ?? title,
                                                    data: data,
                                                    source: src,
                                                    thread: thread,
                                                    messageId: msg.id,
                                                    blockId: block.id
                                                )
                                            }
                                        )
                                    }
                                }
                            }
                        case .block(let block):
                            switch block.kind {
                            case "artifact", "image":
                                artifactRow(block, messageId: msg.id, thread: thread, fileLoader: fileLoader)
                            case "browser_live_view":
                                browserLiveViewCard(block)
                            case "local_approval":
                                localApprovalCard(block, box: box, thread: thread, fileLoader: fileLoader)
                            case "html_preview":
                                CodeHTMLPreviewBlockView(block: block)
                                    .equatable()
                            case "secret_request":
                                CodeSecretRequestCard(
                                    block: block,
                                    onSubmit: { value in
                                        await submitSecretRequest(block: block, value: value, threadId: msg.threadId)
                                    },
                                    onDecline: {
                                        await declineSecretRequest(block: block, threadId: msg.threadId)
                                    }
                                )
                            default:
                                EmptyView()
                            }
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        return CodeHoverActions(alignment: .leading) {
            turn
        } actions: {
            turnActions(msg, box: box, canBranch: canBranch, canPotentiallyRevert: canPotentiallyRevert)
        }
    }

    private func submitSecretRequest(block: CodeTurnBlock, value: String, threadId: String) async -> Bool {
        let requestId = block.questionId ?? block.id
        let fieldKey = block.questions?.first?.id ?? "value"
        return await state.answerCodeQuestion(
            id: requestId,
            action: "accept",
            answers: [fieldKey: [value]],
            threadId: threadId
        )
    }

    private func declineSecretRequest(block: CodeTurnBlock, threadId: String) async {
        let requestId = block.questionId ?? block.id
        _ = await state.answerCodeQuestion(
            id: requestId,
            action: "decline",
            answers: [:],
            threadId: threadId
        )
    }

    /// How long a turn ran: from the request to the stored reply (memoized to skip repeated ISO8601 parsing).
    private func turnSeconds(_ reply: CodeMessage, previous: CodeMessage?) -> Int? {
        CodeAssistantTurnMemoCache.shared.turnSeconds(reply: reply, previous: previous)
    }

    private func openLightboxIfActive(
        title: String,
        data: Data,
        source: String? = nil,
        thread: CodeThread? = nil,
        threadId: String? = nil,
        messageId: String? = nil,
        blockId: String? = nil,
        attachmentId: String? = nil,
        isLive: Bool = false
    ) {
        let resolvedThread = thread ?? activeThread
        let ownerThreadId = threadId ?? thread?.id ?? detachedMacPaneThreadId
        if let boundThreadId {
            if let ownerThreadId, ownerThreadId != boundThreadId { return }
        } else {
            guard state.codeDestination == .threads else { return }
            if let ownerThreadId, state.selectedCodeThreadId != ownerThreadId { return }
        }

        let appState = state
        let tid = ownerThreadId ?? resolvedThread?.id
        let pid = resolvedThread?.projectId ?? activeProject?.id
        let isLocal = tid.map { appState.isLocalCodeThread($0) } ?? isActiveThreadLocal

        let rawMessages: [CodeMessage] = tid.map { unobservedMessages(forThreadId: $0) } ?? []
        let hidingId = (interaction.editingThreadId == tid) ? interaction.editingMessageId : nil
        let shownMessages = hidingId == nil ? rawMessages : rawMessages.filter { $0.id != hidingId }
        let liveRun: CodeLiveRun? = tid.map { appState.codeThreadBox(for: $0).liveRun }
            ?? (boundThreadId == nil ? appState.pendingDraftCodeRun : nil)

        let entries = CodeThreadImageGallery.collect(
            messages: shownMessages,
            livePendingImages: liveRun?.pendingImages ?? [],
            liveLayout: liveRun?.renderSnapshot.layout
        )

        let matchedIndex = CodeThreadImageGallery.resolveIndex(
            in: entries,
            matching: CodeThreadImageGallery.Target(
                messageId: messageId,
                blockId: blockId,
                attachmentId: attachmentId,
                source: source,
                title: title,
                isLive: isLive
            )
        )

        func makePreviewLoader(for src: String) -> @Sendable () async -> Data? {
            { @Sendable in
                await MorphInlineImageView.resolveSendableData(source: src) { resolved in
                    await appState.loadCodeFileData(
                        source: resolved,
                        projectId: pid,
                        threadId: tid,
                        isLocal: isLocal,
                        preferPreview: true
                    )
                }
            }
        }

        func makeOriginalLoader(for src: String) -> @Sendable () async -> Data? {
            { @Sendable in
                await MorphInlineImageView.resolveSendableData(source: src) { resolved in
                    await appState.loadCodeFileData(
                        source: resolved,
                        projectId: pid,
                        threadId: tid,
                        isLocal: isLocal,
                        preferPreview: false
                    )
                }
            }
        }

        var slides: [MorphLightboxImageSlide] = entries.enumerated().map { idx, entry in
            let isTapped = idx == matchedIndex
            switch entry.payload {
            case .source(let previewSource, let originalSource):
                return MorphLightboxImageSlide(
                    id: entry.id,
                    title: isTapped ? title : entry.title,
                    data: isTapped ? data : nil,
                    loadData: isTapped ? nil : makePreviewLoader(for: previewSource),
                    loadOriginal: makeOriginalLoader(for: originalSource)
                )
            case .attachment(let attId, let b64):
                return MorphLightboxImageSlide(
                    id: entry.id,
                    title: isTapped ? title : entry.title,
                    data: isTapped ? data : nil,
                    loadData: isTapped ? nil : { @Sendable in
                        await CodeAttachmentDataCache.decode(id: attId, base64: b64)
                    }
                )
            }
        }

        let initialIndex: Int
        if let matchedIndex {
            initialIndex = matchedIndex
        } else {
            let fallbackOriginal: (@Sendable () async -> Data?)? = {
                guard let source, !source.isEmpty else { return nil }
                return makeOriginalLoader(for: source)
            }()
            slides.append(MorphLightboxImageSlide(
                title: title,
                data: data,
                loadOriginal: fallbackOriginal
            ))
            initialIndex = slides.count - 1
        }

        lightboxImage = MorphLightboxImageItem(slides: slides, initialIndex: initialIndex)
    }

    private func answerText(
        _ markdown: String,
        messageId: String,
        thread: CodeThread? = nil,
        imageHints: [String: CodeTurnImageSupport.MarkdownImageHint] = [:],
        findState: CodeMessageFindState?,
        quoteJumpTarget: CodeMessageQuoteJumpTarget?,
        fileLoader: @escaping (String) async -> Data?
    ) -> some View {
        MorphMarkdownText(
            markdown,
            scale: .reading,
            preserveLineBreaks: false,
            imageLoader: fileLoader,
            imageHints: imageHints,
            onTapImage: { title, data in
                openLightboxIfActive(title: title, data: data, thread: thread, messageId: messageId)
            },
            onTapImageSource: { title, data, source in
                openLightboxIfActive(title: title, data: data, source: source, thread: thread, messageId: messageId)
            },
            selectableText: true,
            findMessageId: messageId,
            findState: findState,
            quoteJumpContainer: .answer,
            quoteJumpTarget: quoteJumpTarget
        )
        .equatable()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func artifactRow(_ block: CodeTurnBlock, messageId: String, thread: CodeThread?, fileLoader: @escaping (String) async -> Data?) -> some View {
        let isImage = CodeTurnImageSupport.isImageBlock(block)

        if let src = CodeTurnImageSupport.imageSource(for: block) {
            let knownSize: CGSize? = {
                guard let w = block.imageWidth, let h = block.imageHeight, w > 0, h > 0 else { return nil }
                return CGSize(width: CGFloat(w), height: CGFloat(h))
            }()
            MorphInlineImageView(
                source: src,
                alt: "",
                maxHeight: MorphInlineImageView.singleMaxHeight,
                knownSize: knownSize,
                loader: fileLoader,
                onTap: { title, data in
                    openLightboxIfActive(
                        title: block.title ?? title,
                        data: data,
                        source: src,
                        thread: thread,
                        messageId: messageId,
                        blockId: block.id
                    )
                }
            )
        } else {
            Button {
                let localURL: URL? = block.filePath.flatMap { path in
                    guard let pid = thread?.projectId ?? activeProject?.id else { return nil }
                    return state.resolveLocalCodeFileURL(
                        source: path,
                        projectId: pid,
                        threadId: thread?.id ?? activeThread?.id,
                        isLocal: state.isLocalCodeProject(pid)
                    )
                }
                openedFile = MorphFileItem(
                    id: block.id,
                    name: block.title ?? block.filePath.map { ($0 as NSString).lastPathComponent } ?? L("Document"),
                    path: block.filePath,
                    mimeType: block.mimeType,
                    text: block.content,
                    source: block.artifactId.map { "/v1/code/artifacts/\($0)/content" } ?? block.filePath,
                    localURL: localURL
                )
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isImage ? "photo" : "doc.text")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                        .frame(width: 26, height: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(block.title ?? L("Document Artifact"))
                            .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                            .lineLimit(1)
                        Text(block.filePath ?? block.mimeType ?? L("Open Preview"))
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text(L("Preview"))
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous).fill(AnymorphColor.bgGrouped))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(flatCardChrome)
                .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
        }
    }

    private func openExternalURL(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    private func browserLiveViewCard(_ block: CodeTurnBlock) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                MorphServiceIcon("safari")
                VStack(alignment: .leading, spacing: 1) {
                    Text(block.title ?? L("Browser Session"))
                        .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                    if let profile = block.browserProfile {
                        Text(L("Profile %@", profile))
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                    }
                }
                Spacer()
                if let fallbackURL = block.liveViewUrl.flatMap(URL.init(string:)) {
                    Button(L("Open Live View")) {
                        openExternalURL(fallbackURL)
                    }
                    .anymorphButton(size: .md, appearance: .solid)
                }
            }
            if let desc = block.content, !desc.isEmpty {
                Text(desc)
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
            }
        }
        .padding(12)
        .background(flatCardChrome)
    }

    /// An approval stored on a reply: a plan from Plan mode gets the plan card, anything else the tool card.
    @ViewBuilder
    private func localApprovalCard(
        _ block: CodeTurnBlock,
        approval: CodeApproval? = nil,
        box: CodeThreadBox? = nil,
        thread: CodeThread?,
        fileLoader: @escaping (String) async -> Data?
    ) -> some View {
        let resolvedBox = box ?? thread.map { state.codeThreadBox(for: $0.id) }
        let apr = approval ?? block.approvalId.flatMap { id in
            resolvedBox?.approvals.first { $0.id == id }
        }
        if (apr?.actionKind ?? block.actionKind) == "plan_approval", let plan = apr ?? planApproval(from: block, thread: thread) {
            planApprovalCard(plan, fileLoader: fileLoader)
        } else {
            toolApprovalCard(block, approval: apr, box: resolvedBox, threadId: thread?.id)
        }
    }

    /// A plan approval rebuilt from its block when the approval list has not loaded it yet.
    private func planApproval(from block: CodeTurnBlock, thread: CodeThread?) -> CodeApproval? {
        guard let approvalId = block.approvalId else { return nil }
        return CodeApproval(
            id: approvalId,
            threadId: thread?.id ?? "",
            projectId: thread?.projectId ?? "",
            memberId: thread?.memberId ?? "",
            target: thread?.executionTarget ?? .local,
            actionKind: "plan_approval",
            title: block.title ?? L("Implementation Plan"),
            summary: block.content ?? "",
            payload: block.content ?? "",
            allowThreadAllowed: false,
            status: block.status ?? "pending",
            createdAt: ""
        )
    }

    /// Natural-language intent-first approval card: leads with plain-language intent + affected target summary,
    /// placing raw command/diff preview inside a collapsible "세부 내용 보기" disclosure. 거절 swaps the buttons
    /// for a field where the member may say why.
    @ViewBuilder
    private func toolApprovalCard(
        _ block: CodeTurnBlock,
        approval: CodeApproval? = nil,
        box: CodeThreadBox? = nil,
        threadId fallbackThreadId: String? = nil
    ) -> some View {
        let resolvedBox = box ?? fallbackThreadId.map { state.codeThreadBox(for: $0) }
        let apr = approval ?? block.approvalId.flatMap { id in
            resolvedBox?.approvals.first { $0.id == id }
        }
        standardApprovalCard(block, approval: apr, threadId: fallbackThreadId)
    }

    private func standardApprovalCard(_ block: CodeTurnBlock, approval apr: CodeApproval?, threadId fallbackThreadId: String?) -> some View {
        let status = apr?.status ?? block.status ?? "pending"
        let isPending = status == "pending"
        let allowThread = apr?.allowThreadAllowed ?? block.allowThreadAllowed ?? false
        let prefix = apr?.commandPrefix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let allowsPrefix = allowThread && apr?.allowPrefixAllowed == true && !prefix.isEmpty
        let command = apr?.commandPreview?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let diff = apr?.diffPreview?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let summary = apr?.summary.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fallback = summary.isEmpty ? (apr?.payload ?? block.content ?? "") : summary
        let threadId = apr?.threadId ?? fallbackThreadId ?? activeThread?.id
        let cardKey = block.approvalId ?? block.id
        let hasTechnicalDetails = !command.isEmpty || !diff.isEmpty
        let intentSummary: String = {
            if !summary.isEmpty { return summary }
            if !command.isEmpty {
                let firstLine = command.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? command
                return L("Run terminal command: %@", firstLine.prefix(80))
            }
            if !diff.isEmpty {
                return L("Apply file changes to the workspace.")
            }
            return fallback
        }()

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                // The approval's own kind first, so a block saved without one still shows the service's logo.
                CodeApprovalIcon(
                    actionKind: apr?.actionKind ?? block.actionKind,
                    size: 13,
                    weight: .semibold,
                    color: AnymorphColor.fgPrimary
                )
                Text(block.title ?? L("Approval Required"))
                    .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                Spacer()
                if isPending {
                    Text(L("Y Allow · N Deny"))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, monospaced: true)
                }
                // The buttons show that the card waits, so the badge only names the decision.
                if !isPending {
                    AnymorphBadge(CodeApprovalStatus.label(status))
                }
            }

            if !intentSummary.isEmpty {
                Text(intentSummary)
                    .anymorphText(.callout, weight: .base, color: AnymorphColor.fgPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if hasTechnicalDetails {
                MorphCodeApprovalDetailsScope(
                    interaction: interaction,
                    cardKey: cardKey,
                    command: command,
                    diff: diff
                )
            }

            if isPending, let aprId = block.approvalId {
                MorphCodeApprovalFeedbackScope(interaction: interaction, approvalId: aprId) { isProvidingFeedback in
                    if isProvidingFeedback {
                        rejectionField(aprId: aprId, threadId: threadId)
                            .transition(.opacity)
                    } else {
                        // The buttons span the card, and wrap to a second line where they do not fit side by side.
                        MorphFlowLayout(fillsLines: true) {
                            approvalButtons(aprId: aprId, threadId: threadId, allowThread: allowThread, prefix: allowsPrefix ? prefix : nil)
                        }
                        .transition(.opacity)
                    }
                }
            }
        }
        .padding(12)
        .background(flatCardChrome)
    }

    private func allowOnce(aprId: String, threadId: String?) {
        Task { await state.decideCodeApproval(id: aprId, decision: "allow_once", threadId: threadId) }
    }

    @ViewBuilder
    private func approvalButtons(aprId: String, threadId: String?, allowThread: Bool, prefix: String?) -> some View {
        Button {
            allowOnce(aprId: aprId, threadId: threadId)
        } label: {
            Text(L("Allow Once"))
                .frame(maxWidth: .infinity)
        }
        .anymorphButton(size: .md, appearance: .solid)
        .help(L("Allow Once (⏎)"))

        if allowThread {
            Button {
                Task { await state.decideCodeApproval(id: aprId, decision: "allow_thread", threadId: threadId) }
            } label: {
                Text(L("Allow for This Thread"))
                    .frame(maxWidth: .infinity)
            }
            .anymorphButton(size: .md, appearance: .secondary)
        }

        if let prefix {
            Button {
                Task {
                    await state.decideCodeApprovalWithFeedback(
                        id: aprId,
                        decision: "allow_prefix",
                        prefix: prefix,
                        scope: "project",
                        threadId: threadId
                    )
                }
            } label: {
                // As wide as the prefix up to 220 points, then truncated in the middle.
                Text(L("Always Allow: %@", prefix))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 220)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(maxWidth: .infinity)
            }
            .anymorphButton(size: .md, appearance: .secondary)
            .help(L("Run commands starting with %@ in this project without asking", prefix))
        }

        Button {
            feedbackApprovalId = aprId
        } label: {
            Text(L("Deny__v2"))
                .frame(maxWidth: .infinity)
        }
        .anymorphButton(size: .md, appearance: .secondary)
        .help(L("Deny (Esc)"))
    }

    /// The optional reason field that 거절 opens in place of the buttons, with 거절 and 취소 under it.
    private func rejectionField(aprId: String, threadId: String?) -> some View {
        MorphCodeRejectionField(
            onSubmit: { reason in sendRejection(aprId: aprId, threadId: threadId, reason: reason) },
            onCancel: {
                feedbackApprovalId = nil
            }
        )
    }

    /// Rejects with the reason in the field, or with none when the member left it empty.
    private func sendRejection(aprId: String, threadId: String?, reason: String) {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        feedbackApprovalId = nil
        Task {
            await state.decideCodeApprovalWithFeedback(id: aprId, decision: "denied", reason: trimmed, threadId: threadId)
        }
    }

    /// A command or diff an approval would run or apply, with cached syntax colors and bounded line count.
    private func approvalPreview(_ text: String, language: String, maxHeight: CGFloat) -> some View {
        MorphCodeApprovalPreviewView(text: text, language: language, maxHeight: maxHeight)
            .equatable()
    }

    /// Plan mode's answer, reviewed: one click implements it under default permissions, Full access or a fresh
    /// context, as Claude Code offers after a plan. 수정 요청 keeps Plan mode and returns to the composer.
    private func planReviewBar(_ msg: CodeMessage, thread: CodeThread) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                CodeApprovalIcon(actionKind: "plan_approval", size: 13, weight: .semibold, color: AnymorphColor.fgPrimary)
                Text(L("Review Plan · Start Implementation"))
                    .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    planImplementButtons(msg, thread: thread)
                    Spacer(minLength: 8)
                    planRevisionButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    planImplementButtons(msg, thread: thread)
                    planRevisionButton
                }
            }
        }
        .padding(12)
        .background(flatCardChrome)
    }

    @ViewBuilder
    private func planImplementButtons(_ msg: CodeMessage, thread: CodeThread) -> some View {
        Button(L("Implement with Approvals")) {
            implementPlan(msg, thread: thread, accessMode: .defaultPermissions, clearContext: false)
        }
        .anymorphButton(size: .md, appearance: .solid)
        .help(L("Implements with default permissions. Risky actions will ask for approval each time."))
        Button {
            implementPlan(msg, thread: thread, accessMode: .fullAccess, clearContext: false)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "bolt")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(AnymorphColor.accessFull)
                Text(L("Implement with Full Access"))
            }
        }
        .anymorphButton(size: .md, appearance: .secondary)
        .help(L("Implements while running workspace actions without asking."))
        Button(L("Implement in New Context")) {
            implementPlan(msg, thread: thread, accessMode: .defaultPermissions, clearContext: true)
        }
        .anymorphButton(size: .md, appearance: .secondary)
        .help(L("Compacts the thread into a fresh context containing only the plan before implementing."))
    }

    private var planRevisionButton: some View {
        Button(L("Request changes")) {
            accessModeBinding.wrappedValue = .plan
            interaction.requestComposerFocusSeq &+= 1
        }
        .anymorphButton(size: .md, appearance: .ghost)
        .help(L("Request plan edits from the composer while staying in Plan mode"))
    }

    private func implementPlan(_ msg: CodeMessage, thread: CodeThread, accessMode: CodeAccessMode, clearContext: Bool) {
        bumpSubmitScrollTrigger(for: thread.id)
        boundAccessMode = accessMode
        Task {
            await state.startImplementingPlanMessage(
                thread: thread,
                planMarkdown: msg.content,
                targetAccessMode: accessMode,
                clearContext: clearContext
            )
        }
    }

    /// Antigravity-unified action row under an answer: Lucide copy, fork, revert when files changed, and quiet timestamp.
    @ViewBuilder
    private func turnActions(_ msg: CodeMessage, box: CodeThreadBox?, canBranch: Bool, canPotentiallyRevert: Bool) -> some View {
        if !msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            copyButton(msg)
        }
        // A side chat continues as a thread from its bar, with the thread's conversation in front of its own.
        if canBranch, !isSideChat {
            lucideActionButton(.gitBranch, label: L("Branch Thread Here")) {
                Task { await state.forkCodeThread(threadId: msg.threadId, messageId: msg.id) }
            }
        }
        if let changes = msg.fileChanges, !changes.isEmpty {
            if canPotentiallyRevert {
                MorphCodeRevertButtonScope(box: box) {
                    revertCandidate = msg
                }
            }
            Text(fileChangeSummary(changes))
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, tabular: true)
                .lineLimit(1)
                .padding(.horizontal, 4)
        }
        Text(MorphPalette.timeLabel(msg.createdAt))
            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, tabular: true)
            .padding(.horizontal, 4)
    }

    /// Antigravity Lucide copy icon, isolated in a tiny leaf view so copy feedback never invalidates the row or list.
    private func copyButton(_ msg: CodeMessage) -> some View {
        MorphCodeCopyMessageButton(interaction: interaction, messageId: msg.id) {
            copyMessage(msg)
        }
    }

    /// "파일 2개 변경 +12 −3", as Codex sums up a turn's edits.
    private func fileChangeSummary(_ changes: [CodeGitFileChange]) -> String {
        let added = changes.reduce(0) { $0 + $1.additions }
        let removed = changes.reduce(0) { $0 + $1.deletions }
        return L("Files changed (%1$@) +%2$@ −%3$@", changes.count, added, removed)
    }

    private func copyMessage(_ msg: CodeMessage) {
        copyText(msg.content)
        interaction.copiedThreadId = msg.threadId
        copiedMessageId = msg.id
        Task {
            try? await Task.sleep(for: .seconds(1.4))
            if copiedMessageId == msg.id {
                copiedMessageId = nil
                interaction.copiedThreadId = nil
            }
        }
    }

    private var flatCardChrome: some View {
        RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous)
            .fill(AnymorphColor.bgCard)
            .overlay(
                RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous)
                    .strokeBorder(AnymorphColor.strokeLight, lineWidth: 1)
            )
    }

    // MARK: - Codex Composer (context shelf + attachments + @mentions + card)

    /// Submits the composer prompt and kicks off the Codex-style smooth upward scroll transition. A window bound to
    /// one thread sends straight to it; the main window sends to the selection or the new-thread screen.
    private func submitPrompt(mode: CodeFollowUpMode? = nil) {
        guard !composerInput.isMissingRequiredText else { return }
        voiceDictator.stop()
        promptHistoryIndex = nil
        promptHistorySavedDraft = ""
        let commandText = composerInput.prompt
        if !isSideChat, let question = MorphCodeSlashCommand.sideChatQuestion(commandText) {
            // `/side <question>` asks it in a new side chat and leaves the thread alone.
            guard let thread = activeThread else {
                state.showInfo(L("Open a thread to start a side chat."))
                return
            }
            composerInput = CodeComposerInput()
            Task { await state.showCodeSideChat(for: thread, question: question) }
            return
        }
        // A side chat answers questions; it schedules no loops and keeps no memory commands.
        if !isSideChat, let loopCmd = CodeLoopCommand.parse(commandText) {
            composerInput = CodeComposerInput()
            Task {
                await state.handleCodeLoopCommand(
                    loopCmd,
                    thread: activeThread,
                    project: activeProject,
                    model: modelBinding.wrappedValue,
                    effort: effortBinding.wrappedValue,
                    accessMode: accessModeBinding.wrappedValue
                )
            }
            return
        }
        if !isSideChat, let memoryCmd = CodeMemoryCommand.parse(commandText) {
            composerInput = CodeComposerInput()
            Task {
                await state.handleCodeMemoryCommand(
                    memoryCmd,
                    thread: activeThread,
                    project: activeProject
                )
            }
            return
        }
        guard let boundThreadId else {
            guard let submission = state.beginCodePromptSubmit(mode: mode) else { return }
            bumpSubmitScrollTrigger()
            Task { await state.finishCodePromptSubmit(submission) }
            return
        }
        let input = boundDraft.input
        let attachments = boundDraft.attachments
        let quotes = boundDraft.quotes
        let references = CodeContextReference.sanitized(boundDraft.references)
        let wasVoiceDictated = boundDraft.voiceDictated
        guard boundDraft.processingImages == 0,
              input.hasSubmittableText || !attachments.isEmpty || !quotes.isEmpty
                || !references.isEmpty
        else { return }
        // The bound-window path takes no reference field, so the references go in as the request's
        // `[Referenced context]` block, as for a daemon that predates them.
        guard let submission = state.beginCodePromptForThread(
            threadId: boundThreadId,
            rawPrompt: input.prompt(inlining: references),
            attachments: attachments,
            quotes: quotes,
            inputSource: wasVoiceDictated ? .voice : nil,
            model: boundModel,
            effort: boundEffort,
            accessMode: boundAccessMode,
            followUpMode: mode
        ) else { return }
        bumpSubmitScrollTrigger(for: boundThreadId)
        boundDraft.input = CodeComposerInput()
        boundDraft.attachments = []
        boundDraft.quotes = []
        boundDraft.references = []
        boundDraft.voiceDictated = false
        persistBoundDraft()
        Task {
            let sent = await state.finishCodePromptForThread(submission)
            // A request that did not go out comes back into an untouched composer.
            if !sent, boundDraft.input.prompt.isEmpty, boundDraft.attachments.isEmpty, boundDraft.quotes.isEmpty, boundDraft.references.isEmpty {
                boundDraft.input = input
                boundDraft.attachments = attachments
                boundDraft.quotes = quotes
                boundDraft.references = references
                boundDraft.voiceDictated = wasVoiceDictated
                persistBoundDraft()
            }
        }
    }

    // MARK: - Composer Text, Attachments & Bound-Window Drafts

    private var composerInput: CodeComposerInput {
        get { boundThreadId == nil ? state.unobservedCodeComposerInput : boundDraft.unobservedInput }
        nonmutating set {
            if boundThreadId == nil {
                state.setCodeComposerInputProgrammatically(newValue)
            } else {
                boundDraft.setInputProgrammatically(newValue)
            }
        }
    }

    // Selection ranges, mentions and dictation are relative to the visible text, not the slash prefix.
    private var composerText: String {
        get { boundThreadId == nil ? state.unobservedCodeComposerText : boundDraft.unobservedText }
        nonmutating set {
            var next = composerInput
            next.text = newValue
            composerInput = next
        }
    }

    private var composerIsEmpty: Bool {
        boundThreadId == nil ? state.codeComposerIsEmpty : boundDraft.isEmpty
    }

    private var composerHasNonWhitespace: Bool {
        boundThreadId == nil ? state.codeComposerHasNonWhitespace : boundDraft.hasNonWhitespace
    }

    private var composerHasSubmittableText: Bool {
        boundThreadId == nil ? state.codeComposerHasSubmittableText : boundDraft.hasSubmittableText
    }

    private var composerChips: [CodeComposerChip] {
        boundThreadId == nil ? state.codeComposerChips : boundDraft.chips
    }

    private var composerExternalSyncRevision: Int {
        boundThreadId == nil ? state.codeComposerExternalSyncRevision : boundDraft.externalSyncRevision
    }

    private func resolvedComposerFastTextBinding() -> MorphFastTextBinding {
        stableFastTextBindingBox.onUserTextChange = { newValue in
            handleUserComposerTextChange(newValue)
        }
        if boundThreadId == nil {
            let sharedState = state
            return stableFastTextBindingBox.binding(
                get: { sharedState.unobservedCodeComposerText },
                set: { sharedState.setCodeComposerTextFromUser($0) }
            )
        } else {
            let holder = boundDraft
            return stableFastTextBindingBox.binding(
                get: { holder.unobservedText },
                set: { holder.setTextFromUser($0) }
            )
        }
    }

    private func handleUserComposerTextChange(_ newValue: String) {
        let oldValue = composerChangeTracker.previousText
        composerChangeTracker.previousText = newValue
        if voiceDictator.isActive {
            voiceDictator.syncUserEdit(newValue)
        }
        if composerVoiceDictated, !voiceDictator.isActive, !newValue.hasNonWhitespaceContent {
            composerVoiceDictated = false
        }
        if isApplyingHistory {
            isApplyingHistory = false
        } else if promptHistoryIndex != nil {
            promptHistoryIndex = nil
        }
        updateSlash(old: oldValue, new: newValue)
        updateMention(old: oldValue, new: newValue)
        liftThreadLinks(old: oldValue, new: newValue)
        if boundThreadId != nil {
            composerChangeTracker.boundDraftPersistTask?.cancel()
            composerChangeTracker.boundDraftPersistTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                persistBoundDraft()
            }
        }
    }

    private func syncAfterProgrammaticComposerChange() {
        let oldValue = composerChangeTracker.previousText
        let newValue = composerText
        composerChangeTracker.previousText = newValue
        if voiceDictator.isActive {
            voiceDictator.syncUserEdit(newValue)
        }
        if composerVoiceDictated, !voiceDictator.isActive, !newValue.hasNonWhitespaceContent {
            composerVoiceDictated = false
        }
        if isApplyingHistory {
            isApplyingHistory = false
        } else if promptHistoryIndex != nil {
            promptHistoryIndex = nil
        }
        updateSlash(old: oldValue, new: newValue)
        updateMention(old: oldValue, new: newValue)
        liftThreadLinks(old: oldValue, new: newValue)
    }

    private func clearActiveSlash() {
        if popoverState.activeSlash != nil {
            popoverState.activeSlash = nil
        }
        if popoverState.slashInput != .none {
            popoverState.slashInput = .none
        }
    }

    private func updateSlash(old: String, new: String) {
        if isApplyingSlash {
            isApplyingSlash = false
            clearActiveSlash()
            return
        }
        let detected: CodeComposerSlashMatch?
        if let win = composerTextBridge.selectionWindow?(72, 72) {
            if let local = CodeComposerSlashMatch.active(in: win.windowText, utf16Caret: win.caretOffsetInWindowUTF16) {
                detected = CodeComposerSlashMatch(
                    start: win.windowStartUTF16 + local.start,
                    end: win.windowStartUTF16 + local.end,
                    query: local.query,
                    usesUTF16Offsets: true
                )
            } else {
                detected = nil
            }
        } else if let selection = composerTextBridge.currentSelection?() {
            detected = CodeComposerSlashMatch.active(in: new, utf16Caret: selection.location)
        } else {
            detected = CodeComposerSlashMatch.active(old: old, new: new)
        }

        let nextSlash: CodeComposerSlashInput
        if let detected {
            nextSlash = .query(detected.query)
        } else if composerChips.isEmpty, CodeComposerSlashInput.isAwaitingGoal(new) {
            nextSlash = .awaitingGoal
        } else {
            nextSlash = .none
        }

        if popoverState.activeSlash != detected {
            popoverState.activeSlash = detected
        }
        if popoverState.slashInput != nextSlash {
            popoverState.slashInput = nextSlash
            popoverState.highlightedIndex = 0
        }
    }

    /// The thread's last turn was stopped or failed and the composer is empty, so Send turns into Resume.
    private var canResumeStoppedTurn: Bool {
        guard let thread = activeThread, thread.status != "running" else { return false }
        let box = state.codeThreadBox(for: thread.id)
        let _ = box.messagesRevision
        return CodeTurnResume.isOffered(
            messages: unobservedMessages(forThreadId: thread.id),
            composerText: composerIsEmpty ? "" : (composerHasNonWhitespace ? "x" : " "),
            hasAttachments: !composerAttachments.isEmpty || !composerQuotes.isEmpty || !composerReferences.isEmpty,
            isBusy: box.hasLiveRun,
            isDictating: isDictating
        )
    }

    private var composerAttachments: [CodeImageAttachment] {
        boundThreadId == nil ? state.codeComposerAttachments : boundDraft.attachments
    }

    private var composerQuotes: [CodeQuote] {
        boundThreadId == nil ? state.codeComposerQuotes : boundDraft.quotes
    }

    /// The threads, pull requests, projects and models waiting in the composer: the shared composer's for the main
    /// window, the window's own for a bound one.
    private var composerReferences: [CodeContextReference] {
        boundThreadId == nil ? state.codeComposerReferences : boundDraft.references
    }

    private func addComposerReference(_ ref: CodeContextReference) {
        guard boundThreadId != nil else {
            state.addCodeComposerReference(ref)
            return
        }
        guard let clean = CodeContextReference.sanitized([ref]).first else { return }
        guard !boundDraft.references.contains(where: { $0.key == clean.key }) else { return }
        guard boundDraft.references.count < CodeContextReference.maxCount else {
            state.showInfo(L("A request references up to %@ items.", CodeContextReference.maxCount))
            return
        }
        boundDraft.references.append(clean)
    }

    private func removeComposerReference(_ ref: CodeContextReference) {
        if boundThreadId == nil {
            state.removeCodeComposerReference(id: ref.id, kind: ref.kind)
        } else {
            boundDraft.references.removeAll { $0.key == ref.key }
        }
    }

    /// Turns the thread links that just arrived in the composer, as a paste of Copy Thread Link does, into `@thread`
    /// mentions: each link leaves the text and its thread waits above the composer as a chip. A link stays text
    /// when its thread is unknown here, when another daemon holds the thread (the request's daemon could not read
    /// it), or when the request already carries as many references as it may.
    private func liftThreadLinks(old: String, new: String) {
        // O(1) fast exit for single-character typing on large drafts: use `NSString.length` (O(1) even on
        // foreign `NSBigMutableString` bridged from NSTextView/UITextView) instead of `.utf8.count`.
        let newLen = (new as NSString).length
        let oldLen = (old as NSString).length
        let charDelta = abs(newLen - oldLen)
        if newLen > 2_048, charDelta < 20, let win = composerTextBridge.selectionWindow?(160, 160) {
            guard CodeThreadLink.containsThreadLinkMarker(win.windowText) else { return }
        }
        guard let lifted = CodeThreadLink.lifting(from: new, previous: old, resolve: linkedThreadReference) else { return }
        let waiting = composerReferences
        let fresh = lifted.references.filter { ref in !waiting.contains { $0.key == ref.key } }
        guard waiting.count + fresh.count <= CodeContextReference.maxCount else { return }
        for ref in fresh {
            addComposerReference(ref)
        }
        // The change below is not typing: it opens no mention or slash popover.
        clearActiveMentionAndCancel()
        clearActiveSlash()
        isApplyingMention = true
        isApplyingSlash = true
        composerText = lifted.text
        composerFocused = true
    }

    /// The `@thread` reference for a linked thread id, or nil for a thread this composer cannot reference: one that
    /// is not in the member's list, or one on the other daemon than the request goes to.
    private func linkedThreadReference(_ threadId: String) -> CodeContextReference? {
        guard let thread = state.codeThreads.first(where: { $0.id == threadId }),
              state.isLocalCodeThread(threadId) == isActiveThreadLocal else { return nil }
        return MorphComposerMentionItem.thread(thread).contextReference
    }

    /// Opens what a reference chip points at: a thread chip selects that thread, a pull request chip opens its page.
    /// Project and model chips lead nowhere.
    private func openContextReference(_ ref: CodeContextReference) {
        switch ref.kindValue {
        case .thread:
            guard let thread = state.codeThreads.first(where: { $0.id == ref.id }) else { return }
            Task { await state.selectCodeThread(thread) }
        case .pr:
            guard let link = ref.url,
                  let url = URL(string: link),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return }
            openExternalURL(url)
        case .project, .model, nil:
            return
        }
    }

    private var composerVoiceDictated: Bool {
        get { boundThreadId == nil ? state.codeComposerVoiceDictated : boundDraft.voiceDictated }
        nonmutating set {
            if boundThreadId == nil {
                state.codeComposerVoiceDictated = newValue
            } else {
                boundDraft.voiceDictated = newValue
            }
        }
    }

    private func removeComposerQuote(_ quote: CodeQuote) {
        if boundThreadId == nil {
            state.removeCodeComposerQuote(id: quote.id)
        } else {
            boundDraft.quotes.removeAll { $0.id == quote.id }
        }
    }

    private var composerProcessingImages: Int {
        boundThreadId == nil ? state.codeComposerProcessingImages : boundDraft.processingImages
    }

    /// The model, effort and permission mode the composer sends with: the main window's, or a bound window's own.
    /// A pick on an idle thread is saved on the thread so the member's other devices show it too.
    private var modelBinding: Binding<String> {
        let base = boundThreadId == nil ? $state.selectedCodeModel : $boundModel
        return Binding(get: { base.wrappedValue }, set: { base.wrappedValue = $0; saveComposerPick(model: $0) })
    }

    private var effortBinding: Binding<CodeReasoningEffort> {
        let base = boundThreadId == nil ? $state.selectedCodeEffort : $boundEffort
        return Binding(get: { base.wrappedValue }, set: { base.wrappedValue = $0; saveComposerPick(effort: $0) })
    }

    private var accessModeBinding: Binding<CodeAccessMode> {
        let base = boundThreadId == nil
            ? $state.selectedCodeAccessMode
            : Binding(get: { interaction.boundAccessMode }, set: { interaction.boundAccessMode = $0 })
        return Binding(get: { base.wrappedValue }, set: { base.wrappedValue = $0; saveComposerPick(accessMode: $0) })
    }

    /// Saves the composer's model, effort and permission mode on the open thread. A running turn keeps its own
    /// model until the member switches it, so a pick made while it runs is not saved here.
    private func saveComposerPick(
        model: String? = nil,
        effort: CodeReasoningEffort? = nil,
        accessMode: CodeAccessMode? = nil
    ) {
        guard let thread = activeThread, activeRun == nil else { return }
        let isBound = boundThreadId != nil
        state.saveCodeComposerSettings(
            threadId: thread.id,
            model: model ?? (isBound ? boundModel : state.selectedCodeModel),
            effort: effort ?? (isBound ? boundEffort : state.selectedCodeEffort),
            accessMode: accessMode ?? (isBound ? interaction.boundAccessMode : state.selectedCodeAccessMode)
        )
    }

    /// Starts a bound window on its thread's model, effort and permission mode, or the composer's where the thread
    /// has none.
    private func loadBoundSettings() {
        let model = activeThread?.model ?? state.selectedCodeModel
        boundModel = model
        boundEffort = activeThread?.reasoningEffort ?? state.preferredCodeEffort(for: model)
        boundAccessMode = activeThread?.accessMode ?? state.selectedCodeAccessMode
    }

    private var boundDraftKey: String? {
        boundThreadId.map { "thread:\($0)" }
    }

    /// Bumped when something outside this window, such as a preview snapshot, adds to the bound thread's draft.
    private var boundDraftRevision: Int {
        boundThreadId.flatMap { state.codeDraftRevisionByThread[$0] } ?? 0
    }

    /// Writes the bound window's composer into the thread's saved draft, so the main window finds it there.
    private func persistBoundDraft() {
        guard let key = boundDraftKey else { return }
        let draft = CodeComposerDraft(
            text: boundDraft.input.prompt,
            attachments: boundDraft.attachments,
            quotes: boundDraft.quotes,
            voiceDictated: boundDraft.voiceDictated && boundDraft.input.text.hasNonWhitespaceContent
        )
        guard state.codeDraftsByKey[key] != (draft.isEmpty ? nil : draft) else { return }
        state.storeCodeDraft(draft, forKey: key)
    }

    /// Reads the thread's saved draft into the bound window's composer.
    private func loadBoundDraft() {
        guard let key = boundDraftKey else { return }
        let draft = state.codeDraftsByKey[key] ?? CodeComposerDraft()
        if draft.text != boundDraft.input.prompt {
            boundDraft.input = CodeComposerInput(prompt: draft.text, skills: state.codeSkills)
        }
        if draft.attachments != boundDraft.attachments {
            boundDraft.attachments = draft.attachments
        }
        if draft.quotes != boundDraft.quotes {
            boundDraft.quotes = draft.quotes
        }
        if draft.voiceDictated != boundDraft.voiceDictated {
            boundDraft.voiceDictated = draft.voiceDictated
        }
    }

    private func attachImages(_ picked: [MorphPickedImage]) {
        guard boundThreadId != nil else {
            state.attachCodeImages(picked)
            return
        }
        guard !picked.isEmpty else { return }
        boundDraft.processingImages += picked.count
        Task {
            var unreadable: [String] = []
            for item in picked {
                let result = await Task.detached(priority: .userInitiated) { MorphAppState.readCodeImage(item) }.value
                boundDraft.processingImages -= 1
                switch result {
                case .success(let attachment):
                    boundDraft.attachments.append(attachment)
                case .failure(let failure):
                    unreadable.append(failure.name)
                }
            }
            if !unreadable.isEmpty {
                let names = unreadable.map { "‘\($0)’" }.joined(separator: ", ")
                state.showError(L("Couldn't attach image: %@. Make sure it's a valid image file such as PNG, JPEG, or HEIC.", names))
            }
        }
    }

    private func attachFiles(_ urls: [URL]) {
        guard boundThreadId != nil else {
            state.attachCodeFiles(urls)
            return
        }
        let images = urls.filter { CodeImagePasteDecision.isImageFile($0) }
        let documents = urls.filter { !CodeImagePasteDecision.isImageFile($0) }
        attachImages(images.map { .file($0) })
        guard !documents.isEmpty else { return }
        boundDraft.processingImages += documents.count
        Task {
            var failed: [String] = []
            for url in documents {
                let attachment = await Task.detached(priority: .userInitiated) { Self.readDocumentAttachment(url) }.value
                boundDraft.processingImages -= 1
                if let attachment {
                    boundDraft.attachments.append(attachment)
                } else {
                    failed.append(url.lastPathComponent)
                }
            }
            if !failed.isEmpty {
                let names = failed.map { "‘\($0)’" }.joined(separator: ", ")
                state.showError(L("Couldn't attach files: %@ (maximum size is 15 MB).", names))
            }
        }
    }

    /// A document or code file as an attachment, up to 15 MB, as the shared composer reads one.
    private nonisolated static func readDocumentAttachment(_ url: URL) -> CodeImageAttachment? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), !data.isEmpty, data.count <= 15 * 1024 * 1024 else { return nil }
        let ext = url.pathExtension.lowercased()
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType
            ?? (ext == "md" || ext == "markdown" ? "text/markdown" : "application/octet-stream")
        return CodeImageAttachment(
            id: UUID().uuidString,
            path: url.path,
            name: url.lastPathComponent,
            mimeType: mime,
            sizeBytes: Int64(data.count),
            dataBase64: data.base64EncodedString()
        )
    }

    private func removeAttachment(id: String) {
        if boundThreadId == nil {
            state.removeCodeAttachment(id: id)
        } else {
            boundDraft.attachments.removeAll { $0.id == id }
        }
    }

    // MARK: - Prompt History (↑ / ↓)

    /// Steps through sent requests: -1 goes to an older one, +1 back toward the unsent draft. The field asks only
    /// once the caret has reached the start of its first line (↑) or the end of its last (↓), and only while no
    /// popover takes the arrows. Nil leaves the key to the field.
    private func navigatePromptHistory(_ delta: Int) -> MorphComposerHistoryStep? {
        let history = state.codePromptHistory
        if delta < 0 {
            guard !history.isEmpty else { return nil }
            let next: Int
            if let index = promptHistoryIndex {
                next = index + 1
            } else {
                promptHistorySavedDraft = composerInput.prompt
                next = 0
            }
            // At the oldest request ↑ stays put rather than moving the caret.
            guard next < history.count else { return promptHistoryIndex != nil ? .recalled : nil }
            applyHistoryText(history[next], index: next)
            return .recalled
        }
        guard let index = promptHistoryIndex else { return nil }
        if index <= 0 || index - 1 >= history.count {
            applyHistoryText(promptHistorySavedDraft, index: nil)
            promptHistorySavedDraft = ""
            return .draft
        }
        applyHistoryText(history[index - 1], index: index - 1)
        return .recalled
    }

    private func applyHistoryText(_ text: String, index: Int?) {
        promptHistoryIndex = index
        guard text != composerInput.prompt else { return }
        // The change below keeps the history position and opens no mention or slash popover.
        isApplyingHistory = true
        isApplyingMention = true
        isApplyingSlash = true
        composerInput = CodeComposerInput(prompt: text, skills: state.codeSkills)
    }

    // MARK: - Voice Dictation

    private var isDictating: Bool {
        voiceDictator.isActive
    }

    private var composerDictation: MorphComposerDictation {
        let mappedPhase: MorphComposerDictation.Phase
        switch voiceDictator.phase {
        case .idle: mappedPhase = .idle
        case .connecting: mappedPhase = .connecting
        case .recording: mappedPhase = .recording
        case .finalizing: mappedPhase = .finalizing
        }
        let hasSendableContent = mappedPhase != .idle && (
            voiceDictator.hasCapturedSpeech
                || composerHasSubmittableText
                || !composerAttachments.isEmpty
                || !composerQuotes.isEmpty
                || !composerReferences.isEmpty
        )
        return MorphComposerDictation(
            phase: mappedPhase,
            audioLevels: voiceDictator.audioLevels,
            elapsedSeconds: voiceDictator.elapsedSeconds,
            isSendingAfterFinalize: voiceDictator.isSendingAfterFinalize,
            isSilentWarning: voiceDictator.isSilentWarning,
            canSend: hasSendableContent && composerProcessingImages == 0,
            onStart: { startDictation() },
            onStopKeepingText: {
                voiceDictator.stopAndKeep()
                composerFocused = true
            },
            onSend: {
                voiceDictator.finishAndSend {
                    submitPrompt()
                }
            },
            onAlternateSend: {
                let alternate = state.codeFollowUpMode.alternate
                voiceDictator.finishAndSend {
                    submitPrompt(mode: alternate)
                }
            },
            onCancel: {
                let hadPriorVoice = voiceDictatedBeforeSession
                voiceDictator.cancel()
                if !hadPriorVoice {
                    composerVoiceDictated = false
                }
                composerFocused = true
            }
        )
    }

    /// Starts Azure realtime dictation (`gpt-live-transcribe`) at the current cursor position in the composer.
    private func startDictation() {
        guard !isDictating else {
            voiceDictator.stopAndKeep()
            return
        }
        voiceDictatedBeforeSession = composerVoiceDictated
        let currentText = composerText
        let currentSelection = composerTextBridge.currentSelection?()
        let recentFileNames: [String] = (activeProject.flatMap { state.codeGitStatusByProject[$0.id]?.files } ?? [])
            .prefix(12)
            .map { ($0.path as NSString).lastPathComponent }
        let contextKeywords = [
            activeProject?.name,
            activeThread?.branch,
            activeThread?.title,
        ].compactMap { value -> String? in
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        } + recentFileNames + ["Morph Code"]
        let appState = state
        let bridge = composerTextBridge
        voiceDictator.start(
            initialText: currentText,
            selection: currentSelection,
            keywords: contextKeywords,
            prompt: "",
            isComposingMarkedText: { bridge.isComposingMarkedText?() ?? false },
            requestSession: { forceRefresh in
                try await appState.requestVoiceTranscriptionSession(
                    keywords: contextKeywords,
                    prompt: nil,
                    forceRefresh: forceRefresh
                )
            },
            onPatch: { patch in
                if bridge.applyDictationPatch?(patch) != true {
                    composerText = patch.fullText
                }
            },
            onSpeechInserted: {
                composerVoiceDictated = true
            }
        )
        composerFocused = true
    }

    private struct ComposerPopoverResolution {
        let slashInput: CodeComposerSlashInput
        let slashMatches: [MorphCodeSlashCommand]
        let mention: MorphComposerMention?
        let mentionMatches: [MorphComposerMentionItem]
        let showsNoPullRequests: Bool

        var hasSlash: Bool { !slashMatches.isEmpty }
        var hasMention: Bool { !hasSlash && mention != nil && (!mentionMatches.isEmpty || showsNoPullRequests) }
    }

    private func resolveComposerPopovers() -> ComposerPopoverResolution {
        let slashInput = popoverState.slashInput
        let slashMatches: [MorphCodeSlashCommand] = slashInput == .none
            ? []
            : MorphCodeSlashCommand.matching(
                slashInput,
                skills: state.codeSkills,
                inSideChat: isSideChat,
                sideChatAvailable: Self.sideChatAvailable
            )
        let mention = popoverState.activeMention
        let mentionState: (items: [MorphComposerMentionItem], showsNoPullRequests: Bool) = {
            guard slashMatches.isEmpty, let mention else { return ([], false) }
            let mentionPullRequests = mention.trigger == .hash
                ? activeProject.flatMap { state.codeGitPRsByProject[$0.id] }
                : nil
            let mentionModels: [(id: String, name: String)] = mention.trigger == .at
                ? state.availableCodeModels(forThreadId: activeThread?.id).map { (id: $0.id, name: $0.name) }
                : []
            let items = MorphComposerMentionItem.items(
                for: mention,
                files: state.codeFileSearchResults,
                threads: state.codeThreads,
                projects: state.codeProjects,
                models: mentionModels,
                pullRequests: mentionPullRequests ?? [],
                currentThreadId: activeThread?.id
            )
            let showsNoPRs = mention.trigger == .hash && items.isEmpty && mentionPullRequests != nil
            return (items, showsNoPRs)
        }()
        return ComposerPopoverResolution(
            slashInput: slashInput,
            slashMatches: slashMatches,
            mention: mention,
            mentionMatches: mentionState.items,
            showsNoPullRequests: mentionState.showsNoPullRequests
        )
    }

    /// Floating `/` slash command and `@`/`#` mention popover overlay positioned above `composerDock`
    /// OUTSIDE `.safeAreaInset(edge: .bottom)` so opening, filtering, or closing popovers never alters
    /// `safeAreaInsets.bottom` or triggers transcript relayout.
    @ViewBuilder
    private func composerFloatingPopoverOverlay() -> some View {
        let resolved = resolveComposerPopovers()
        let showsGoalHint = !resolved.hasSlash && resolved.slashInput == .awaitingGoal && !isSideChat
        if resolved.hasSlash || showsGoalHint || resolved.hasMention {
            VStack(alignment: .leading, spacing: 8) {
                if resolved.hasSlash {
                    let query: String = if case .query(let needle) = resolved.slashInput { needle } else { "" }
                    slashCommandPopover(commands: resolved.slashMatches, query: query)
                } else if showsGoalHint {
                    Label(L("Describe your goal, then send to start."), systemImage: "target")
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .morphFloatingGlass(.capsule, in: Capsule())
                } else if resolved.hasMention, let mention = resolved.mention {
                    fileMentionPopover(mention: mention, items: resolved.mentionMatches)
                }
            }
            .frame(maxWidth: Self.columnWidth, alignment: .leading)
            .padding(.horizontal, Self.horizontalPadding)
            .padding(.bottom, interaction.composerDockHeight)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private func composerDockBanners() -> some View {
        if let thread = activeThread {
            let box = state.codeThreadBox(for: thread.id)
            let _ = box.messagesRevision
            let hasStoredMessages = state.hasUnobservedCodeMessages(for: thread.id)
            if case .inlineError(let source, let message) = syncPresentation(
                for: thread.id,
                hasMessages: hasStoredMessages,
                hasActiveRun: box.hasLiveRun
            ) {
                inlineSyncErrorBanner(source: source, message: message, thread: thread)
            }
        }

        if let recovery = activeRecoveryBanner {
            poolRecoveryBanner(recovery)
        }

        if let pendingSwitch = activeMidTurnModelSwitch {
            midTurnSwitchBanner(pendingSwitch)
        }

        if let thread = activeThread,
           let swarm = state.codeSwarmsByThreadId[thread.id],
           (!swarm.workers.isEmpty || !(swarm.title ?? "").isEmpty) {
            activeSwarmBanner(swarm: swarm)
        }

        if let thread = activeThread, !state.activeCodeLoops(for: thread.id).isEmpty {
            activeLoopBanner(loops: state.activeCodeLoops(for: thread.id))
        }
    }

    private func composerDock() -> some View {
        // Subscribe ONLY to coarse boundary flags and programmatic sync revisions so normal keystroke-by-keystroke
        // typing never re-evaluates `composerDock()` or its toolbar menus.
        let _ = composerExternalSyncRevision
        let _ = composerIsEmpty
        let hasNonWhitespace = composerHasNonWhitespace
        let hasSubmittableText = composerHasSubmittableText
        let chips = composerChips
        let isMissingRequiredText = !chips.isEmpty && chips.allSatisfy(\.requiresBody) && !hasNonWhitespace
        let fastTextBinding = resolvedComposerFastTextBinding()

        return VStack(alignment: .leading, spacing: 8) {
            composerDockBanners()

            let alternate = state.codeFollowUpMode.alternate
            MorphCodexComposer(
                placeholder: chips.last?.composerPlaceholder ?? composerPlaceholder,
                textBinding: fastTextBinding,
                isBusy: activeRun != nil,
                hasAttachments: !composerAttachments.isEmpty || !composerQuotes.isEmpty || !composerReferences.isEmpty,
                hasCommand: !chips.isEmpty && hasSubmittableText,
                isSendBlocked: composerProcessingImages > 0 || isMissingRequiredText,
                focused: $composerFocused,
                sendsWhileBusy: true,
                onStop: {
                    guard let threadId = activeRun?.threadId else { return }
                    Task { await state.cancelCodeTurn(threadId: threadId) }
                },
                alternateSend: MorphComposerAlternateSend(title: alternate == .queue ? L("Add to Queue") : L("Steer")) {
                    submitPrompt(mode: alternate)
                },
                onCycleMode: {
                    let mode = accessModeBinding
                    mode.wrappedValue = mode.wrappedValue.next
                    state.showInfo(L("Permission mode: %@", mode.wrappedValue.label))
                },
                onMoveSelection: { delta in
                    let resolved = resolveComposerPopovers()
                    let count = resolved.hasSlash ? resolved.slashMatches.count : (resolved.hasMention ? resolved.mentionMatches.count : 0)
                    guard count > 0 else { return false }
                    popoverState.highlightedIndex = (popoverState.highlightedIndex + delta + count) % count
                    popoverState.keyboardSelectionSeq &+= 1
                    return true
                },
                onAcceptSelection: {
                    let resolved = resolveComposerPopovers()
                    if resolved.hasSlash {
                        let idx = min(max(0, popoverState.highlightedIndex), resolved.slashMatches.count - 1)
                        executeSlashCommand(resolved.slashMatches[idx])
                        return true
                    }
                    if resolved.hasMention, !resolved.mentionMatches.isEmpty {
                        let idx = min(max(0, popoverState.highlightedIndex), resolved.mentionMatches.count - 1)
                        applyMention(resolved.mentionMatches[idx])
                        return true
                    }
                    return false
                },
                onDismissPopover: {
                    if isDictating {
                        voiceDictator.cancel()
                        return true
                    }
                    let resolved = resolveComposerPopovers()
                    if resolved.hasSlash {
                        clearActiveSlash()
                        popoverState.highlightedIndex = 0
                        return true
                    }
                    if resolved.hasMention {
                        clearActiveMentionAndCancel()
                        popoverState.highlightedIndex = 0
                        return true
                    }
                    return false
                },
                onEmptyReturn: {
                    let resolved = resolveComposerPopovers()
                    guard !resolved.hasSlash, !resolved.hasMention else { return false }
                    return decidePendingApprovalFromEmptyComposer(decision: "allow_once")
                },
                onEscapeBeforeStop: {
                    let resolved = resolveComposerPopovers()
                    guard !resolved.hasSlash, !resolved.hasMention else { return false }
                    return decidePendingApprovalFromEmptyComposer(decision: "denied")
                },
                attachmentTray: composerAttachmentTray,
                imageIntake: MorphComposerImageIntake(
                    attach: { attachPicked($0) },
                    onDropTargetChange: { isFieldDropTargeted = $0 }
                ),
                isDropTargeted: isWorkspaceDropTargeted || isFieldDropTargeted,
                dropLabel: L("Drop files to attach"),
                showsShelf: activeThread == nil && activeRun == nil,
                queueTray: composerQueueTray,
                onHistory: { delta in
                    // The popovers own the arrows while they are open.
                    let resolved = resolveComposerPopovers()
                    guard !resolved.hasSlash, !resolved.hasMention else { return nil }
                    return navigatePromptHistory(delta)
                },
                dictation: composerDictation,
                textBridge: composerTextBridge,
                nextPrompt: chips.isEmpty && activeRun == nil && activeThread?.status != "running" ? activeThread?.nextPrompt : nil,
                onResume: chips.isEmpty && canResumeStoppedTurn ? {
                    composerText = CodeTurnResume.prompt
                    submitPrompt()
                } : nil,
                onSubmit: { submitPrompt() }
            ) {
                codeShelf
            } leading: {
                toolsMenu
                MorphCodeAccessModeMenu(mode: accessModeBinding)
            } trailing: {
                MorphCodeModelMenu(state: state, model: modelBinding, effort: effortBinding, openSerial: modelPickerOpenSerial)
                MorphCodeEffortMenu(state: state, model: modelBinding.wrappedValue, effort: effortBinding)
                    .padding(.leading, 2)
            }
        }
        .animation(AnymorphMotion.submit, value: activeThread?.queue?.map(\.id) ?? [])
        .withoutAnimationOnThreadSwitch(activeThread?.id)
        .frame(maxWidth: Self.columnWidth)
        .padding(.horizontal, Self.horizontalPadding)
        .padding(.top, 8)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity)
        .background {
            LinearGradient(
                stops: [
                    .init(color: AnymorphColor.bgBase.opacity(0), location: 0),
                    .init(color: AnymorphColor.bgBase.opacity(0.8), location: 0.25),
                    .init(color: AnymorphColor.bgBase, location: 0.45),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .padding(.top, -20)
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
    }

    /// Requests waiting for the running turn, drawn on the composer's shelf plate with Codex's controls for each:
    /// move, edit, send now and delete. Sends waiting in the offline outbox sit right above them.
    private var composerQueueTray: AnyView? {
        let outboxTray = composerOutboxTray
        let queueTray = composerServerQueueTray
        let combinedQueue: AnyView?
        switch (outboxTray, queueTray) {
        case (nil, nil): combinedQueue = nil
        case let (outbox?, nil): combinedQueue = outbox
        case let (nil, queue?): combinedQueue = queue
        case let (outbox?, queue?):
            combinedQueue = AnyView(VStack(alignment: .leading, spacing: 0) {
                outbox
                queue
            })
        }
        guard let thread = activeThread, let goal = thread.goal else { return combinedQueue }
        let threadId = thread.id
        let banner = MorphCodeGoalBanner(
            goal: goal,
            actions: MorphCodeGoalActions(
                pause: { Task { await state.pauseCodeThreadGoal(threadId: threadId) } },
                resume: { Task { await state.resumeCodeThreadGoal(threadId: threadId) } },
                complete: { Task { await state.completeCodeThreadGoal(threadId: threadId) } },
                save: { text, criteria in
                    Task { await state.setCodeThreadGoal(threadId: threadId, text: text, criteria: criteria) }
                },
                clear: { Task { await state.clearCodeThreadGoal(threadId: threadId) } }
            )
        )
        return AnyView(VStack(spacing: 0) {
            banner
            if let combinedQueue { combinedQueue }
        })
    }

    /// Sends the server has not acknowledged yet, kept in the persistent offline outbox (ENG-7628).
    private var composerOutboxTray: AnyView? {
        guard let thread = activeThread else { return nil }
        let items = state.codePendingOutboxByThread[thread.id] ?? []
        guard !items.isEmpty else { return nil }
        return AnyView(MorphCodeOutboxTray(
            items: items,
            onRetry: { item in
                state.retryCodeOutboxItem(id: item.id)
            },
            onDiscard: { item in state.discardCodeOutboxItem(id: item.id) }
        ))
    }

    private var composerServerQueueTray: AnyView? {
        guard let thread = activeThread, let queue = thread.queue, !queue.isEmpty else { return nil }
        let threadId = thread.id
        return AnyView(MorphCodeQueueTray(
            queue: queue,
            editingItemId: editingQueueItemId,
            compact: isCompactWidth,
            runningModel: thread.model,
            modelOptions: state.availableCodeModels(forThreadId: threadId),
            actions: MorphCodeQueueActions(
                move: { itemId, delta in
                    Task { await state.moveCodeQueueItem(threadId: threadId, itemId: itemId, by: delta) }
                },
                beginEdit: { item in
                    editingQueueItemId = item.id
                },
                saveEdit: { item, text in saveQueueEdit(item, text: text, threadId: threadId) },
                cancelEdit: { editingQueueItemId = nil },
                sendNow: { item in
                    Task { await state.sendCodeQueueItemNow(threadId: threadId, itemId: item.id) }
                },
                delete: { item in
                    Task { await state.deleteCodeQueueItem(threadId: threadId, itemId: item.id) }
                }
            )
        ))
    }

    /// Antigravity-style Lucide icon button for quiet message & queue actions.
    private func lucideActionButton(_ kind: MorphLucideKind, label: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            MorphLucideIcon(kind, size: 14)
        }
        .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
        .disabled(disabled)
        .help(label)
        .accessibilityLabel(label)
    }

    private func saveQueueEdit(_ item: CodeQueuedPrompt, text: String, threadId: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        editingQueueItemId = nil
        Task { await state.editCodeQueueItem(threadId: threadId, itemId: item.id, prompt: trimmed) }
    }

    private var isCompactWidth: Bool {
        false
    }

    /// The attachments waiting in the composer card; a click opens one, the remove button takes it out.
    /// The quoted passages and attachments waiting in the composer, the quotes first as the agent reads them.
    private var composerAttachmentTray: AnyView? {
        let attachments = composerAttachments
        let quotes = composerQuotes
        let references = composerReferences
        let processing = composerProcessingImages
        let chips = composerChips
        guard !chips.isEmpty || !attachments.isEmpty || !quotes.isEmpty || !references.isEmpty || processing > 0 else { return nil }
        return AnyView(VStack(alignment: .leading, spacing: 8) {
            if !chips.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(chips, id: \.chipKey) { chip in
                            Button {
                                var updated = composerInput
                                updated.removeChip(chip)
                                isApplyingSlash = true
                                composerInput = updated
                                composerFocused = true
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: chip.composerIcon)
                                    Text(chip.composerTitle).lineLimit(1)
                                    Image(systemName: "xmark").imageScale(.small)
                                }
                                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgPrimary)
                            }
                            .morphPill(.secondary, height: 26)
                            .accessibilityLabel(L("Remove %@", chip.composerTitle))
                        }
                    }
                    .padding(.vertical, 1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !quotes.isEmpty {
                MorphComposerQuoteTray(quotes: quotes) { quote in
                    removeComposerQuote(quote)
                }
                .environment(\.morphOpenFileLocation, openFileLocationAction(for: activeThread))
            }
            if !references.isEmpty {
                CodeReferenceShelf(
                    references: references,
                    onRemove: { removeComposerReference($0) },
                    onOpen: { openContextReference($0) }
                )
            }
            if !attachments.isEmpty || processing > 0 {
                MorphComposerAttachmentTray(
                    attachments: attachments,
                    processingCount: processing,
                    onOpen: { attachment in
                        Task {
                            let data: Data?
                            if let base64 = attachment.dataBase64, !base64.isEmpty {
                                data = await CodeAttachmentDataCache.decode(id: attachment.id, base64: base64)
                            } else {
                                data = await MorphAttachmentDataLoader.loadData(for: attachment)
                            }
                            guard let data else { return }
                            if attachment.isImage {
                                let imageAttachments = attachments.filter(\.isImage)
                                if imageAttachments.count > 1,
                                   let tappedIndex = imageAttachments.firstIndex(where: { $0.id == attachment.id }) {
                                    let slides = imageAttachments.map { item -> MorphLightboxImageSlide in
                                        let isTapped = item.id == attachment.id
                                        return MorphLightboxImageSlide(
                                            id: "composer:\(item.id)",
                                            title: item.name,
                                            data: isTapped ? data : nil,
                                            loadData: isTapped ? nil : { @Sendable in
                                                if let b64 = item.dataBase64, !b64.isEmpty {
                                                    return await CodeAttachmentDataCache.decode(id: item.id, base64: b64)
                                                }
                                                return await MorphAttachmentDataLoader.loadData(for: item)
                                            }
                                        )
                                    }
                                    lightboxImage = MorphLightboxImageItem(slides: slides, initialIndex: tappedIndex)
                                } else {
                                    lightboxImage = MorphLightboxImageItem(title: attachment.name, data: data)
                                }
                            } else {
                                openedFile = MorphFileItem(
                                    id: attachment.id,
                                    name: attachment.name,
                                    path: attachment.path,
                                    mimeType: attachment.mimeType,
                                    text: nil,
                                    source: nil,
                                    data: data
                                )
                            }
                        }
                    },
                    onRemove: { attachment in
                        removeAttachment(id: attachment.id)
                    }
                )
            }
        })
    }

    private struct RecoveryBannerModel {
        let message: String
        let fallback: CodeModelOption?
        let isError: Bool
    }

    private struct MidTurnSwitchBannerModel {
        let threadId: String
        let runningModelId: String
        let runningEffort: CodeReasoningEffort?
        let targetModelId: String
        let targetEffort: CodeReasoningEffort
        let runningLabel: String
        let targetButtonLabel: String
        let isModelChanged: Bool
        let isTargetUnavailable: Bool
    }

    private var activeMidTurnModelSwitch: MidTurnSwitchBannerModel? {
        guard activeRun != nil, let thread = activeThread else { return nil }
        let options = state.availableCodeModels(forThreadId: thread.id)
        let selectedModel = modelBinding.wrappedValue
        let selectedEffort = effortBinding.wrappedValue
        guard CodeModelSwitch.differs(
            activeModel: thread.model,
            activeEffort: thread.reasoningEffort,
            selectedModel: selectedModel,
            selectedEffort: selectedEffort,
            options: options
        ) else {
            return nil
        }
        let runningName = CodeModelMenu.name(of: thread.model, in: options)
        let targetName = CodeModelMenu.name(of: selectedModel, in: options)
        let isModelChanged = !CodeModelMenu.isSameModel(thread.model, selectedModel)
        let runningLabel: String
        let targetButtonLabel: String
        if isModelChanged {
            runningLabel = L("Running %@", runningName)
            targetButtonLabel = targetName
        } else {
            let curEffort = thread.reasoningEffort ?? .medium
            runningLabel = L("Running %1$@ (%2$@)", runningName, curEffort.label)
            targetButtonLabel = selectedEffort.label
        }
        return MidTurnSwitchBannerModel(
            threadId: thread.id,
            runningModelId: thread.model,
            runningEffort: thread.reasoningEffort,
            targetModelId: selectedModel,
            targetEffort: selectedEffort,
            runningLabel: runningLabel,
            targetButtonLabel: targetButtonLabel,
            isModelChanged: isModelChanged,
            isTargetUnavailable: state.codeModelIssue(for: selectedModel) != nil
        )
    }

    private func midTurnSwitchBanner(_ model: MidTurnSwitchBannerModel) -> some View {
        let isSwitching = state.switchingCodeModelThreadIds.contains(model.threadId)
        let switchAction = HStack(spacing: 6) {
            Button {
                let access = accessModeBinding.wrappedValue
                Task {
                    await state.switchRunningCodeThreadModel(
                        threadId: model.threadId,
                        model: model.targetModelId,
                        effort: model.targetEffort,
                        accessMode: access
                    )
                }
            } label: {
                if isSwitching {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text(L("Switching…"))
                    }
                } else {
                    Text(L("Switch to %@ now", model.targetButtonLabel))
                }
            }
            .morphPill(.primary)
            .disabled(isSwitching || model.isTargetUnavailable)

            Button {
                modelBinding.wrappedValue = model.runningModelId
                if let effort = model.runningEffort {
                    effortBinding.wrappedValue = effort
                }
                if boundThreadId == nil {
                    state.saveCurrentCodeDraft()
                }
            } label: {
                MorphLucideIcon(.x, size: 11)
                    .foregroundStyle(AnymorphColor.fgTertiary)
            }
            .buttonStyle(.morphPlain)
            .help(L("Keep running model"))
            .accessibilityLabel(L("Keep running model"))
        }

        let leadingIcon = Group {
            if let brand = MorphBrand(codeModelId: model.runningModelId) {
                MorphBrandMark(brand, size: 12.5, color: AnymorphColor.fgSecondary)
            } else {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgSecondary)
            }
        }

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                leadingIcon
                Text(model.runningLabel)
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                switchAction
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    leadingIcon
                    Text(model.runningLabel)
                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                switchAction
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(flatCardChrome)
    }

    private var activeRecoveryBanner: RecoveryBannerModel? {
        let model = modelBinding.wrappedValue
        if let issue = state.codeModelIssue(for: model) {
            return RecoveryBannerModel(
                message: "\(issue.modelName) · \(issue.reason)",
                fallback: issue.fallback,
                isError: false
            )
        }
        if let err = state.codeTurnErrorBanner, err.threadId == activeThread?.id {
            let healthyFallback = state.availableCodeModels.first {
                $0.id != "auto" && $0.id != "orchestrator" && $0.id != model && $0.available == true
            }
            return RecoveryBannerModel(
                message: err.message,
                fallback: healthyFallback,
                isError: true
            )
        }
        return nil
    }

    private func inlineSyncErrorBanner(
        source: CodeThreadSyncSource,
        message: String,
        thread: CodeThread
    ) -> some View {
        let retryButton = Button(L("Retry")) {
            Task { await state.retryCodeThreadSync(threadId: thread.id) }
        }
        .morphPill(.secondary)

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Image(systemName: source == .cloud ? "icloud.slash" : "exclamationmark.triangle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(source.emptyErrorTitle)
                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                        .lineLimit(1)
                    Text(message)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                retryButton
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: source == .cloud ? "icloud.slash" : "exclamationmark.triangle")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                    Text(source.emptyErrorTitle)
                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(message)
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    .lineLimit(2)
                retryButton
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(flatCardChrome)
    }

    private func poolRecoveryBanner(_ banner: RecoveryBannerModel) -> some View {
        let actionButtons = HStack(spacing: 6) {
            if let fallback = banner.fallback {
                Button(L("Switch to %@", CodeModelMenu.name(fallback))) {
                    state.rememberCodeDefaultModel(fallback.id)
                    modelBinding.wrappedValue = fallback.id
                    effortBinding.wrappedValue = state.preferredCodeEffort(
                        for: fallback.id,
                        in: state.availableCodeModels
                    )
                    state.codeTurnErrorBanner = nil
                }
                .morphPill(.primary)
            }
            Button(L("Providers")) {
                state.openSettings(.providers)
            }
            .morphPill(.secondary)
            if banner.isError {
                Button {
                    state.codeTurnErrorBanner = nil
                } label: {
                    MorphLucideIcon(.x, size: 11)
                        .foregroundStyle(AnymorphColor.fgTertiary)
                }
                .buttonStyle(.morphPlain)
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                Text(banner.message)
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    .lineLimit(2)
                Spacer(minLength: 6)
                actionButtons
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                    Text(banner.message)
                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                actionButtons
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(flatCardChrome)
    }

    private var slashPopoverMaxHeight: CGFloat {
        isSideChat ? 236 : 344
    }

    private func slashCommandPopover(commands: [MorphCodeSlashCommand], query: String) -> some View {
        MorphCodeSlashCommandPopover(
            commands: commands,
            query: query,
            highlightedIndex: popoverState.highlightedIndex,
            keyboardSelectionSeq: popoverState.keyboardSelectionSeq,
            maxListHeight: slashPopoverMaxHeight,
            onSelect: { executeSlashCommand($0) },
            onHoverIndex: { popoverState.highlightedIndex = $0 },
            onManageSkills: {
                if let match = popoverState.activeSlash {
                    var updated = composerInput
                    updated.text = match.removing(from: updated.text)
                    applyComposerInputFromSlash(updated)
                }
                clearActiveSlash()
                popoverState.highlightedIndex = 0
                state.openSettings(.skills)
            }
        )
    }

    private static func workflowChip(for prefix: String) -> CodeComposerChip? {
        switch prefix.lowercased() {
        case "/goal": return .goal
        case "/boost": return .boost
        case "/swarm": return .swarm
        case "/teamwork": return .teamwork
        case "/grill-me": return .grillMe
        case "/learn": return .learn
        default: return nil
        }
    }

    private func applyComposerInputFromSlash(_ next: CodeComposerInput) {
        guard next != composerInput else { return }
        isApplyingSlash = true
        composerInput = next
    }

    private func executeSlashCommand(_ cmd: MorphCodeSlashCommand) {
        let currentInput = composerInput
        let strippedText: String
        if let match = popoverState.activeSlash {
            strippedText = match.removing(from: currentInput.text)
        } else {
            strippedText = ""
        }
        var nextInput = CodeComposerInput(text: strippedText, chips: currentInput.chips)
        clearActiveSlash()
        popoverState.highlightedIndex = 0
        switch cmd.action {
        case .accessMode(let mode):
            applyComposerInputFromSlash(nextInput)
            accessModeBinding.wrappedValue = mode
            state.showInfo(L("Switched to %@ mode.", mode.label))
        case .effort(let effort):
            applyComposerInputFromSlash(nextInput)
            // A level the model does not run at moves to its nearest level, as the Effort menu offers.
            let picked = effort.nearest(in: CodeModelMenu.efforts(of: modelBinding.wrappedValue, in: state.availableCodeModels))
            effortBinding.wrappedValue = picked
            state.rememberCodeDefaultEffort(picked, for: modelBinding.wrappedValue)
            state.showInfo(L("Effort: %@", picked.label))
        case .compact:
            applyComposerInputFromSlash(nextInput)
            if let threadId = activeThread?.id {
                Task { await state.compactCodeThread(threadId: threadId) }
            } else {
                state.showInfo(L("No thread to compact."))
            }
        case .loop:
            nextInput.addChip(.loop(interval: "5m"))
            applyComposerInputFromSlash(nextInput)
        case .memory:
            applyComposerInputFromSlash(nextInput)
            state.openSettings(.memory)
        case .review:
            nextInput.addChip(.review)
            applyComposerInputFromSlash(nextInput)
        case .workflow(let prefix):
            if let chip = Self.workflowChip(for: prefix) {
                nextInput.addChip(chip)
                applyComposerInputFromSlash(nextInput)
            } else {
                applyComposerInputFromSlash(CodeComposerInput(prompt: "\(prefix) "))
            }
        case .skill(let skill):
            nextInput.addChip(.skill(name: skill.slashToken, path: skill.path))
            applyComposerInputFromSlash(nextInput)
        case .diff:
            applyComposerInputFromSlash(nextInput)
            state.showCodeInspectorTab(.changes)
        case .terminal:
            applyComposerInputFromSlash(nextInput)
            state.showCodeInspectorTab(.terminal)
        case .fork:
            applyComposerInputFromSlash(nextInput)
            if let tid = activeThread?.id {
                Task { await state.forkCodeThread(threadId: tid) }
            }
        case .sideChat:
            applyComposerInputFromSlash(nextInput)
            guard let thread = activeThread else {
                state.showInfo(L("Open a thread to start a side chat."))
                return
            }
            // The side chat's composer takes the focus.
            Task { await state.showCodeSideChat(for: thread) }
            return
        case .clear, .newThread:
            applyComposerInputFromSlash(nextInput)
            state.startNewCodeThreadHere()
        }
        composerFocused = true
    }

    private func activeSwarmBanner(swarm: CodeSwarmState) -> some View {
        let activeCount = swarm.activeWorkers.count
        let workingCount = swarm.workingCount
        let trimmedTitle = swarm.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let titleText = trimmedTitle.isEmpty ? L("Swarm Collaboration") : trimmedTitle
        let statusLabel = workingCount > 0 ? L("%1$@/%2$@ running", workingCount, activeCount) : L("%@ waiting", activeCount)
        let statusColor = workingCount > 0 ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "person.3.sequence")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                Text(titleText)
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
                if activeCount > 0 {
                    Text(statusLabel)
                        .anymorphText(.caption, weight: .base, color: statusColor, tabular: true)
                }
                Spacer(minLength: 6)
                if !swarm.board.isEmpty {
                    Button(isSwarmBoardExpanded ? L("Hide Board") : L("Board %@", swarm.board.count)) {
                        isSwarmBoardExpanded.toggle()
                    }
                    .anymorphButton(size: .inline, appearance: .ghost)
                }
            }

            if !swarm.workers.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(swarm.workers) { worker in
                            swarmWorkerChip(worker: worker, coordinatorThreadId: swarm.threadId)
                        }
                    }
                }
            }

            if isSwarmBoardExpanded && !swarm.board.isEmpty {
                swarmBoardPreview(messages: Array(swarm.board.suffix(6)))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .morphSurfaceBackground(
            in: RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous),
            overlapsContent: true
        )
        .overlay(
            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
        )
    }

    private func swarmWorkerChip(worker: CodeSwarmWorker, coordinatorThreadId: String) -> some View {
        let dotColor: Color
        if worker.isWorking {
            dotColor = AnymorphColor.caution
        } else if worker.isFailed {
            dotColor = AnymorphColor.statusError
        } else if worker.isKilled {
            dotColor = AnymorphColor.fgTertiary
        } else {
            dotColor = AnymorphColor.statusDone
        }
        let nameColor = worker.isKilled ? AnymorphColor.fgTertiary : AnymorphColor.fgPrimary
        let shortBranch = worker.branch?.replacingOccurrences(of: "morph/swarm-", with: "") ?? ""

        return HStack(spacing: 5) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Button {
                if let workerThread = state.codeThreads.first(where: { $0.id == worker.threadId }) {
                    Task { await state.selectCodeThread(workerThread) }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(worker.name)
                        .anymorphText(.caption, weight: .emphasis, color: nameColor)
                    if !shortBranch.isEmpty {
                        Text(shortBranch)
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                            .lineLimit(1)
                    }
                }
            }
            .buttonStyle(.morphPlain)
            if worker.isWorking {
                Button {
                    Task { await state.killCodeSwarmWorker(threadId: coordinatorThreadId, name: worker.name) }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                }
                .buttonStyle(.morphPlain)
                .help(L("Stop Worker"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            Capsule(style: .continuous)
                .fill(AnymorphColor.bgCard)
                .overlay(Capsule(style: .continuous).strokeBorder(AnymorphColor.strokeLight, lineWidth: 1))
        )
    }

    private func swarmBoardPreview(messages: [CodeSwarmMessage]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(messages) { post in
                HStack(alignment: .top, spacing: 6) {
                    Text(post.from)
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary, monospaced: true)
                        .frame(minWidth: 56, alignment: .leading)
                    Text(post.body)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgPrimary)
                        .lineLimit(2)
                }
            }
        }
        .padding(.top, 2)
    }

    private func activeLoopBanner(loops: [CodeSchedule]) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "repeat")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(AnymorphColor.fgSecondary)
            if let first = loops.first {
                Text(loops.count == 1 ? L("Loop · %@", first.title) : L("%1$@ Active Loops · %2$@", loops.count, first.title))
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            Button(L("Stop")) {
                Task {
                    await state.handleCodeLoopCommand(
                        .stop,
                        thread: activeThread,
                        project: activeProject,
                        model: modelBinding.wrappedValue,
                        effort: effortBinding.wrappedValue,
                        accessMode: accessModeBinding.wrappedValue
                    )
                }
            }
            .anymorphButton(size: .inline, appearance: .ghost)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .morphSurfaceBackground(
            in: RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous),
            overlapsContent: true
        )
        .overlay(
            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
        )
    }

    private func fileMentionPopover(mention: MorphComposerMention, items: [MorphComposerMentionItem]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(mentionPopoverTitle(mention))
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                Spacer()
                Button(L("Close")) {
                    clearActiveMentionAndCancel()
                    popoverState.highlightedIndex = 0
                }
                .buttonStyle(.morphPlain)
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 2)

            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                let isSelected = idx == min(popoverState.highlightedIndex, max(0, items.count - 1))
                Button {
                    applyMention(item)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.icon)
                            .font(.system(size: 11))
                            .foregroundStyle(AnymorphColor.fgTertiary)
                            .frame(width: 14)
                        Text(item.label)
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgPrimary, monospaced: true)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let detail = item.detail {
                            Text(detail)
                                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                            .fill(isSelected ? AnymorphColor.glassRowHighlight : .clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .onHover { inside in
                    if inside { popoverState.highlightedIndex = idx }
                }
            }
            if items.isEmpty, mention.trigger == .hash {
                Text(L("No matching pull requests"))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
            }
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 6)
        .morphFloatingGlass(.popover, in: RoundedRectangle(cornerRadius: AnymorphRadius.xxl, style: .continuous))
        .morphMacFocusPreserveRegion(.composerAccessory)
    }

    /// The popover's heading: pull requests for `#`, a folder search for `@folder:`, a mention otherwise.
    private func mentionPopoverTitle(_ mention: MorphComposerMention) -> String {
        if mention.trigger == .hash {
            return mention.query.isEmpty ? L("Pull Requests") : "#" + mention.query
        }
        return mention.isFolderSearch ? L("Folder Mention @%@", mention.searchText) : L("Mention @%@", mention.query)
    }

    /// The project and the way of working of a new thread, chosen on the new-task home. The way of working waits
    /// for a project.
    @ViewBuilder
    private var codeShelf: some View {
        MorphCodeProjectMenu(state: state, project: activeProject)
        if let project = activeProject {
            MorphCodeRunModeMenu(state: state)
            if state.codeNewThreadDraft?.mode == .worktree {
                MorphCodeBaseBranchMenu(state: state, projectId: project.id)
            }
        }
    }

    private var toolsMenu: some View {
        MorphCodeToolsMenu(state: state, attachActions: attachActions)
    }

    /// The + menu's ways to attach images and files: the file panel and the clipboard.
    /// Pasting and dropping work without the menu.
    private var attachActions: [MorphComposerAttachAction] {
        [
            MorphComposerAttachAction(id: "file", title: L("Attach Files or Images…"), icon: "paperclip", perform: pickFilesOnMac),
            MorphComposerAttachAction(id: "paste", title: L("Attach from Clipboard"), icon: "doc.on.clipboard", shortcut: "⌘V", perform: pasteAttachmentsFromClipboard),
        ]
    }

    private var composerPlaceholder: String {
        if isSideChat {
            return activeRun != nil ? L("Ask a follow-up on the side") : L("Ask about this thread on the side…")
        }
        if activeRun != nil {
            if state.codeFollowUpMode == .steer, let pendingSwitch = activeMidTurnModelSwitch {
                return L("Switch to %@ and steer", pendingSwitch.targetButtonLabel)
            }
            return state.codeFollowUpMode == .steer ? L("Steer the running task") : L("Queue the next task")
        }
        return accessModeBinding.wrappedValue == .plan ? L("Ask Morph Code to analyze and plan…") : L("Ask Morph Code to build, fix, or explain…")
    }

    /// A side chat's conversation beside the thread it asks about.
    private var isSideChat: Bool {
        activeThread?.isSideChat == true
    }

    private static var sideChatAvailable: Bool {
        true
    }

    private func takeSideChatFocusIfRequested() {
        guard let boundThreadId, state.codeSideChatFocusRequest == boundThreadId else { return }
        state.codeSideChatFocusRequest = nil
        composerFocused = true
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - Attachments & @ Mentions

    /// Sends picked images through image normalization and every other file as a general attachment.
    private func attachPicked(_ picked: [MorphPickedImage]) {
        var images: [MorphPickedImage] = []
        var files: [URL] = []
        for item in picked {
            if case .file(let url) = item, !CodeImagePasteDecision.isImageFile(url) {
                files.append(url)
            } else {
                images.append(item)
            }
        }
        if !images.isEmpty {
            attachImages(images)
        }
        if !files.isEmpty {
            attachFiles(files)
        }
    }

    private func cancelMentionSearchTasks() {
        composerChangeTracker.mentionSearchTask?.cancel()
        composerChangeTracker.mentionSearchTask = nil
        state.codeGitPRsSearchTask?.cancel()
        state.codeGitPRsSearchTask = nil
        state.codeFileSearchTask?.cancel()
        state.codeFileSearchTask = nil
    }

    private func clearActiveMentionAndCancel() {
        if popoverState.activeMention != nil {
            popoverState.activeMention = nil
        }
        cancelMentionSearchTasks()
    }

    /// Opens or closes the `@` popover for the word being typed, wherever it is in the text, and searches the
    /// workspace for it.
    private func updateMention(old: String, new: String) {
        if isApplyingMention {
            isApplyingMention = false
            clearActiveMentionAndCancel()
            return
        }
        guard let projectId = activeProject?.id else {
            clearActiveMentionAndCancel()
            return
        }
        let detected: MorphComposerMention?
        if let win = composerTextBridge.selectionWindow?(72, 72) {
            if let local = MorphComposerMention.active(in: win.windowText, utf16Caret: win.caretOffsetInWindowUTF16) {
                detected = MorphComposerMention(
                    start: win.windowStartUTF16 + local.start,
                    end: win.windowStartUTF16 + local.end,
                    query: local.query,
                    trigger: local.trigger,
                    usesUTF16Offsets: true
                )
            } else {
                detected = nil
            }
        } else if let selection = composerTextBridge.currentSelection?() {
            detected = MorphComposerMention.active(in: new, utf16Caret: selection.location)
        } else {
            detected = MorphComposerMention.active(old: old, new: new)
        }
        guard let mention = detected else {
            clearActiveMentionAndCancel()
            return
        }
        let mentionChanged = popoverState.activeMention != mention
        if mentionChanged {
            popoverState.activeMention = mention
            popoverState.highlightedIndex = 0
        }
        let threadId = activeThread?.id
        composerChangeTracker.mentionSearchTask?.cancel()
        switch mention.trigger {
        case .hash:
            // `#` lists the project's pull requests with debounced, sequence-guarded lookup.
            let query = mention.query.isEmpty ? nil : mention.query
            composerChangeTracker.mentionSearchTask = Task {
                await state.refreshCodeGitPRsDebounced(projectId: projectId, query: query, threadId: threadId)
            }
        case .at:
            let query = mention.searchText
            composerChangeTracker.mentionSearchTask = Task {
                await state.searchCodeFiles(projectId: projectId, threadId: threadId, query: query)
            }
        }
    }

    /// Completes the mention at the caret. `@folder` turns it into a folder search and keeps the popover open.
    private func applyMention(_ item: MorphComposerMentionItem) {
        guard let mention = popoverState.activeMention else { return }
        popoverState.highlightedIndex = 0
        if item == .folderSearch {
            composerText = mention.replacing(
                in: composerText,
                with: "@" + MorphComposerMention.folderPrefix,
                addsSpace: false
            )
            composerFocused = true
            return
        }
        let replacement: String
        switch item {
        case .diff:
            replacement = diffMentionText
        case .folder(let path), .file(let path):
            replacement = "@" + path
        case .folderSearch:
            return
        case .thread, .project, .model, .pullRequest:
            // A thread, project, model or pull request waits above the composer as a chip; its typed token goes.
            clearActiveMentionAndCancel()
            if let ref = item.contextReference {
                addComposerReference(ref)
            }
            let stripped = mention.replacing(in: composerText, with: "", addsSpace: false)
            if stripped != composerText {
                isApplyingMention = true
                composerText = stripped
            }
            composerFocused = true
            return
        }
        clearActiveMentionAndCancel()
        let completed = mention.replacing(in: composerText, with: replacement)
        if completed != composerText {
            isApplyingMention = true
            composerText = completed
        }
        composerFocused = true
    }

    /// What `@diff` puts in the request: the working tree's `git diff`, with the changed files when known.
    private var diffMentionText: String {
        let files = activeProject.flatMap { state.codeGitStatusByProject[$0.id]?.files } ?? []
        guard !files.isEmpty else { return L("@diff(current `git diff` changes in the working tree)") }
        let names = files.prefix(5).map(\.path).joined(separator: ", ")
        let more = files.count > 5 ? L(" and %@ more", files.count - 5) : ""
        return L("@diff(Current `git diff` changed files (%1$@): %2$@%3$@)", files.count, names, more)
    }

    /// The file panel, as a sheet on the window once the + menu has closed.
    private func pickFilesOnMac() {
        DispatchQueue.main.async {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = Self.attachableTypes
            panel.allowsMultipleSelection = true
            panel.canChooseDirectories = false
            panel.canChooseFiles = true
            panel.prompt = L("Attach")
            panel.message = L("Choose images or files to send with your request.")
            let attach: (NSApplication.ModalResponse) -> Void = { response in
                guard response == .OK, !panel.urls.isEmpty else { return }
                attachFiles(panel.urls)
                composerFocused = true
            }
            if let window = NSApp.keyWindow ?? NSApp.mainWindow {
                panel.beginSheetModal(for: window, completionHandler: attach)
            } else {
                attach(panel.runModal())
            }
        }
    }

    /// The + menu's paste: files copied in Finder, or any image on the clipboard, even one that came with text,
    /// which ⌘V would paste as text.
    private func pasteAttachmentsFromClipboard() {
        let fileURLs = NSPasteboard.general.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        if !fileURLs.isEmpty {
            attachFiles(fileURLs)
            composerFocused = true
            return
        }
        guard let picked = MorphPasteboardImages.anyImages(.general) else {
            state.showInfo(L("No files or images to attach on the clipboard."))
            return
        }
        attachImages(picked)
        composerFocused = true
    }
}

// MARK: - Bound-window draft mirroring

/// Keeps a bound window's composer and the thread's saved draft in step: local edits are written to the draft, and a
/// bump of the thread's draft revision, from something that inserted text elsewhere, reloads it.
private struct BoundDraftSync: ViewModifier {
    let isBound: Bool
    let textVersion: Int
    let attachments: [CodeImageAttachment]
    let quotes: [CodeQuote]
    let revision: Int
    let persist: () -> Void
    let reload: () -> Void
    @State private var debounceTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onChange(of: textVersion) { _, _ in
                guard isBound else { return }
                debounceTask?.cancel()
                debounceTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled else { return }
                    persist()
                }
            }
            .onChange(of: attachments) { _, _ in
                if isBound {
                    debounceTask?.cancel()
                    persist()
                }
            }
            .onChange(of: quotes) { _, _ in
                if isBound {
                    debounceTask?.cancel()
                    persist()
                }
            }
            .onChange(of: revision) { _, _ in
                if isBound { reload() }
            }
            .onDisappear {
                if isBound {
                    debounceTask?.cancel()
                    debounceTask = nil
                    persist()
                }
            }
    }
}

// MARK: - Context, cost and composition meter

/// How full the open thread's context window is, "42% · 84k/200k", amber from 75%; a crowded composer row keeps the
/// percentage, then the ring alone. A click opens what fills it: the window in tokens, the estimated cost so far, the
/// Compact circular context ring shown in the top thread header bar; opens breakdown, cost, and `지금 압축` below it.
struct MorphCodeHeaderContextRing: View {
    @Bindable var state: MorphAppState
    let thread: CodeThread

    var body: some View {
        MorphCodeObservationBoundary {
            let box = state.codeThreadBox(for: thread.id)
            if let usage = box.usage, usage.contextWindow > 0 {
                CodeContextUsageMeter(
                    state: state,
                    thread: thread,
                    usage: usage,
                    isLocal: box.isLocal,
                    placement: .belowTrailing
                )
            }
        }
    }
}

/// system, tool, cache and conversation shares, the auto-compact threshold, and 지금 압축 to summarize the
/// conversation now.
struct CodeContextUsageMeter: View {
    @Bindable var state: MorphAppState
    let thread: CodeThread
    let usage: CodeTokenUsage
    let isLocal: Bool
    var placement: MorphDropdownPlacement = .belowTrailing
    @Environment(\.morphComposerDensity) private var density
    @Environment(\.colorScheme) private var colorScheme

    private struct Segment: Identifiable {
        let id: String
        let label: String
        let tokens: Int64
        let tint: Color
    }

    private var percent: Int {
        Int((usage.contextFraction * 100).rounded())
    }

    private var tint: Color {
        usage.contextFraction > 0.75 ? AnymorphColor.caution : AnymorphColor.fgTertiary
    }

    private var cost: Double {
        usage.totalCostUsd ?? 0
    }

    /// The four shares in restrained ink steps, darkest for what the member wrote.
    private var segments: [Segment] {
        guard let breakdown = usage.breakdown else { return [] }
        let parts = [
            Segment(id: "system", label: L("System"), tokens: breakdown.systemTokens ?? 0, tint: AnymorphColor.fgQuaternary),
            Segment(id: "tools", label: L("Tool"), tokens: breakdown.toolTokens ?? 0, tint: AnymorphColor.fgTertiary),
            Segment(id: "cache", label: L("Cache"), tokens: breakdown.cacheTokens ?? 0, tint: AnymorphColor.fgDisabled),
            Segment(id: "conversation", label: L("Conversation"), tokens: breakdown.conversationTokens ?? 0, tint: AnymorphColor.fgSecondary),
        ]
        return parts.contains { $0.tokens > 0 } ? parts : []
    }

    static func costLabel(_ usd: Double) -> String {
        if usd < 0.001 { return "< $0.001" }
        if usd < 1 { return String(format: "$%.3f", usd) }
        return String(format: "$%.2f", usd)
    }

    var body: some View {
        MorphDropdown(placement: placement, width: 286, name: "code-context") {
            VStack(alignment: .leading, spacing: 0) {
                details
                MorphPopoverDivider()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                VStack(alignment: .leading, spacing: 1) {
                    MorphPopoverActionRow(
                        L("Compact Now"),
                        subtitle: L("Compacts using the default CLI method"),
                        systemImage: "arrow.down.right.and.arrow.up.left",
                        trailing: "/compact",
                        isEnabled: !state.isCompactingCodeThread
                    ) {
                        Task { await state.compactCodeThread(threadId: thread.id) }
                    }
                    MorphPopoverActionRow(
                        L("Memory Settings"),
                        subtitle: (thread.memoryMode ?? .inherit).label,
                        systemImage: "brain.head.profile",
                        trailing: "/memory"
                    ) {
                        state.openSettings(.memory)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 6)
            }
        } label: {
            label
        }
        .help(L("Context %1$@%% · %2$@/%3$@ · View details", percent, MorphCodeContextMeter.tokens(usage.contextTokens), MorphCodeContextMeter.tokens(usage.contextWindow)))
        .accessibilityLabel(L("%@%% context used", percent))
        .accessibilityHint(L("Opens context breakdown and cost"))
    }

    private var label: some View {
        let ringLineWidth = CGFloat(MorphChromeStyle.resolved(isDark: colorScheme == .dark).composer.contextRingLineWidth)
        return ZStack {
            if state.isCompactingCodeThread {
                ProgressView().controlSize(.mini)
            } else {
                Circle().stroke(AnymorphColor.strokeBase, lineWidth: ringLineWidth)
                Circle()
                    .trim(from: 0, to: usage.contextFraction)
                    .stroke(tint, style: StrokeStyle(lineWidth: ringLineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        }
        .frame(width: 14, height: 14)
        .frame(width: 28, height: 28)
        .contentShape(Rectangle())
        .modifier(MorphComposerHoverPlate())
    }

    /// Usage breakdown header and metrics, sized and padded to match the Overview panel.
    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(L("Context"))
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                Spacer(minLength: 8)
                Text(L("%@%% used", percent))
                    .anymorphText(.caption, weight: .emphasis, color: usage.contextFraction > 0.75 ? AnymorphColor.caution : AnymorphColor.fgPrimary, tabular: true)
            }

            VStack(alignment: .leading, spacing: 5) {
                compositionBar
                Text(L("%1$@ / %2$@ tokens", usage.contextTokens.formatted(), usage.contextWindow.formatted()))
                    .font(.system(size: 11, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(AnymorphColor.fgTertiary)
            }

            if !segments.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(segments) { segment in
                        legendRow(segment)
                    }
                }
            }

            MorphPopoverDivider()

            VStack(alignment: .leading, spacing: 4) {
                if cost > 0 {
                    detailRow(L("Total Cost (Est.)"), value: Self.costLabel(cost))
                }
                detailRow(
                    L("Input · Output"),
                    value: "\(MorphCodeContextMeter.tokens(usage.inputTokens)) · \(MorphCodeContextMeter.tokens(usage.outputTokens))"
                )
                if let cacheRead = usage.cacheReadTokens, cacheRead > 0 {
                    detailRow(L("Cache Read"), value: MorphCodeContextMeter.tokens(cacheRead))
                }
                if let reasoning = usage.reasoningTokens, reasoning > 0 {
                    detailRow(L("Reasoning (Excl. Context)"), value: MorphCodeContextMeter.tokens(reasoning))
                }
            }

            MorphPopoverDivider()

            VStack(alignment: .leading, spacing: 2) {
                Text(autoCompactTitle)
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                Text(autoCompactDetail)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            let personalTok = (thread.personalMemoryTokens ?? 0) > 0
                ? (thread.personalMemoryTokens ?? 0)
                : (thread.memoryTokens ?? 0)
            if personalTok > 0 {
                MorphPopoverDivider()
                VStack(alignment: .leading, spacing: 4) {
                    detailRow(L("Personal Memory Injected"), value: "\(personalTok.formatted()) tok")
                    if let updatedAt = thread.memoryUpdatedAt, !updatedAt.isEmpty {
                        detailRow(L("Memory Last Updated"), value: String(updatedAt.prefix(16)).replacingOccurrences(of: "T", with: " "))
                    }
                    if let mode = thread.memoryMode, mode != .inherit {
                        detailRow(L("Thread Memory Mode"), value: mode.label)
                    }
                }
            } else if let mode = thread.memoryMode, mode != .inherit {
                MorphPopoverDivider()
                detailRow(L("Thread Memory Mode"), value: mode.label)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 6)
        .task {
            // The threshold lives in the harness settings; read them once if nothing has yet.
            if state.codeHarnessConfig == nil, !state.isLoadingCodeHarnessConfig {
                await state.refreshCodeHarnessConfig(projectId: thread.projectId, local: isLocal)
            }
        }
    }

    /// The window as one track: each share in its ink step when the agent reports them, otherwise the used part.
    private var compositionBar: some View {
        GeometryReader { proxy in
            let window = max(Double(usage.contextWindow), 1)
            HStack(spacing: 1) {
                if segments.isEmpty {
                    Rectangle()
                        .fill(tint)
                        .frame(width: proxy.size.width * usage.contextFraction)
                } else {
                    ForEach(segments.filter { $0.tokens > 0 }) { segment in
                        Rectangle()
                            .fill(segment.tint)
                            .frame(width: max(1, proxy.size.width * min(1, Double(segment.tokens) / window)))
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 6)
        .background(Capsule().fill(AnymorphColor.bgSurface))
        .clipShape(Capsule())
        .accessibilityHidden(true)
    }

    private func legendRow(_ segment: Segment) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: AnymorphRadius.xxs, style: .continuous)
                .fill(segment.tint)
                .frame(width: 6, height: 6)
            Text(segment.label)
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
            Spacer(minLength: 8)
            Text(MorphCodeContextMeter.tokens(segment.tokens))
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func detailRow(_ title: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
            Spacer(minLength: 8)
            Text(value)
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgPrimary, tabular: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var autoCompactTitle: String {
        guard let config = state.codeHarnessConfig else { return L("Auto-Compact") }
        guard config.autoCompactEnabled ?? true else { return L("Auto-Compact Off") }
        return L("Auto-Compact %@", CodeHarnessConfig.tokenLimitLabel(config.effectiveAutoCompactTokens))
    }

    private var autoCompactDetail: String {
        guard let config = state.codeHarnessConfig else { return L("Loading settings.") }
        guard config.autoCompactEnabled ?? true else { return L("You can enable this in Settings.") }
        return L("Auto-compacts when context reaches %@ tokens. Models with smaller windows use their window limit.", CodeHarnessConfig.tokenLimitLabel(config.effectiveAutoCompactTokens))
    }
}

private struct MorphCodeOlderAnchorRequest: Equatable {
    let threadId: String
    let messageId: String
    let seq: Int
}

/// Non-observable box holding the latest measured macOS live-tail height so streaming line wraps never
/// trigger root `MorphCodeWorkspaceView.body` invalidations.
@MainActor
private final class LiveTailHeightBox {
    var height: CGFloat = 0
}

/// Isolated observable holder for `/` slash command and `@`/`#` mention popover state so typing or
/// navigating inside popovers only redraws `composerFloatingPopoverOverlay()` and never invalidates `composerDock()`.
@MainActor
@Observable
private final class MorphCodeComposerPopoverState {
    var slashInput: CodeComposerSlashInput = .none
    var activeSlash: CodeComposerSlashMatch? = nil
    var activeMention: MorphComposerMention? = nil
    var highlightedIndex: Int = 0
    var keyboardSelectionSeq: Int = 0
}

/// Holds a single pointer-stable `MorphFastTextBinding` instance for the lifetime of the workspace view so
/// `composerDock()` never reallocates closures/binding wrappers across renders.
@MainActor
private final class StableFastTextBindingBox {
    var onUserTextChange: ((String) -> Void)?
    private var cachedBinding: MorphFastTextBinding?

    func binding(
        get: @escaping () -> String,
        set: @escaping (String) -> Void
    ) -> MorphFastTextBinding {
        if let cachedBinding {
            return cachedBinding
        }
        let created = MorphFastTextBinding(
            get: get,
            set: { [weak self] newValue in
                set(newValue)
                self?.onUserTextChange?(newValue)
            }
        )
        cachedBinding = created
        return created
    }
}

/// Observable container for a bound window's or side chat's draft state, mirroring `MorphAppState`'s coarse
/// composer signals so live keystrokes never re-evaluate `composerDock()`.
@MainActor
@Observable
private final class MorphCodeBoundDraftHolder {
    @ObservationIgnored private var inputStorage = CodeComposerInput()
    private(set) var isEmpty = true
    private(set) var hasNonWhitespace = false
    private(set) var hasSubmittableText = false
    private(set) var chips: [CodeComposerChip] = []
    private(set) var externalSyncRevision = 0
    private(set) var textVersion = 0
    var attachments: [CodeImageAttachment] = []
    var quotes: [CodeQuote] = []
    var references: [CodeContextReference] = []
    var voiceDictated = false
    var processingImages = 0

    var unobservedInput: CodeComposerInput { inputStorage }
    var unobservedText: String { inputStorage.text }

    var input: CodeComposerInput {
        get { inputStorage }
        set { setInputProgrammatically(newValue) }
    }

    private func syncCoarseSignals(from input: CodeComposerInput) {
        let nextIsEmpty = input.text.isEmpty && input.chips.isEmpty
        if isEmpty != nextIsEmpty { isEmpty = nextIsEmpty }
        let nextHasNonWhitespace = input.text.hasNonWhitespaceContent
        if hasNonWhitespace != nextHasNonWhitespace { hasNonWhitespace = nextHasNonWhitespace }
        let nextHasSubmittable = input.hasSubmittableText
        if hasSubmittableText != nextHasSubmittable { hasSubmittableText = nextHasSubmittable }
        if chips != input.chips { chips = input.chips }
    }

    func setTextFromUser(_ text: String) {
        guard !inputStorage.text.isByteEqual(to: text) else { return }
        inputStorage.text = text
        syncCoarseSignals(from: inputStorage)
    }

    func setInputProgrammatically(_ next: CodeComposerInput) {
        let changed = inputStorage.chips != next.chips || !inputStorage.text.isByteEqual(to: next.text)
        guard changed else { return }
        inputStorage = next
        textVersion &+= 1
        externalSyncRevision &+= 1
        syncCoarseSignals(from: next)
    }
}

/// Non-observable reference box holding the last handled composer text and cancellable mention/draft tasks.
@MainActor
private final class MorphCodeComposerChangeTracker {
    var previousText: String = ""
    var mentionSearchTask: Task<Void, Never>?
    var boundDraftPersistTask: Task<Void, Never>?
}

private struct CodeThreadFindCacheKey: Equatable {
    let threadId: String
    let messagesRevision: Int
    let hidingMessageId: String?
    let normalizedQuery: String
}

/// Off-main-thread base64 decoder and bounded cache for attached prompt images so streaming renders never decode
/// base64 synchronously in `View.body`.
@MainActor
private enum CodeAttachmentDataCache {
    private static var cache: [String: Data] = [:]

    static func decode(id: String, base64: String) async -> Data? {
        if let cached = cache[id] {
            return cached
        }
        let decoded = await Task.detached(priority: .userInitiated) {
            Data(base64Encoded: base64)
        }.value
        guard let decoded else { return nil }
        if cache.count >= 64 {
            cache.removeAll()
        }
        cache[id] = decoded
        return decoded
    }
}

/// Shared `@Observable` interaction state between `MorphCodeWorkspaceView` and its isolated macOS `NSHostingView`
/// warm thread panes, so switching threads never crosses SwiftUI `@State` graph boundaries.
@MainActor
@Observable
private final class MorphCodePaneInteraction {
    var editingThreadId: String?
    var editingMessageId: String?
    var copiedThreadId: String?
    var copiedMessageId: String?
    var expandedApprovalDetailIds: Set<String> = []
    var feedbackApprovalId: String?
    var revertCandidate: CodeMessage?
    var lightboxImage: MorphLightboxImageItem?
    var openedFile: MorphFileItem?
    var submitScrollTriggerByThread: [String: Int] = [:]
    var draftSubmitScrollTrigger = 0
    var olderAnchorRequest: MorphCodeOlderAnchorRequest?
    var findMatchIndex = 0
    var findFocusToken = 0
    var findFocusAlwaysCenter = true
    var lastSyncedFindQuery = ""
    var activeFindResult: CodeThreadFindResult = .empty
    var activeFindThreadId: String?
    var activeFindQuery = ""
    var boundAccessMode: CodeAccessMode = .defaultPermissions
    var requestComposerFocusSeq = 0
    var composerSafeAreaBottom: CGFloat = 0
    var composerDockHeight: CGFloat = 0

    @ObservationIgnored private var cachedFindKey: CodeThreadFindCacheKey?
    @ObservationIgnored private var cachedFindResult: CodeThreadFindResult = .empty
    @ObservationIgnored private var findSearchTask: Task<Void, Never>?
    @ObservationIgnored private var findSearchGeneration: UInt64 = 0

    func cachedFindKeyMatches(
        threadId: String,
        messagesRevision: Int,
        hidingMessageId: String?,
        normalizedQuery: String
    ) -> Bool {
        cachedFindKey == CodeThreadFindCacheKey(
            threadId: threadId,
            messagesRevision: messagesRevision,
            hidingMessageId: hidingMessageId,
            normalizedQuery: normalizedQuery
        )
    }

    func clearAsyncFind() {
        findSearchTask?.cancel()
        findSearchTask = nil
        findSearchGeneration &+= 1
        lastSyncedFindQuery = ""
        if !activeFindResult.matches.isEmpty || !activeFindResult.query.isEmpty {
            activeFindResult = .empty
        }
        if activeFindThreadId != nil {
            activeFindThreadId = nil
        }
        if !activeFindQuery.isEmpty {
            activeFindQuery = ""
        }
    }

    /// Runs `CodeThreadFind.search` off `@MainActor` with optional debouncing (70ms while typing, 0ms on
    /// Return / ⌘G / selection prefill / thread switch), publishing `activeFindResult` once ready.
    func scheduleAsyncFind(
        threadId: String,
        messagesRevision: Int,
        hidingMessageId: String?,
        query rawQuery: String,
        messages: [CodeMessage],
        debounceMs: UInt64,
        onComplete: @escaping @MainActor (CodeThreadFindResult) -> Void
    ) {
        let normalized = CodeThreadFind.normalizeQuery(ComposerTextMetrics.sanitizedSingleLineQuery(rawQuery))
        findSearchTask?.cancel()
        findSearchTask = nil
        findSearchGeneration &+= 1
        let generation = findSearchGeneration
        guard !normalized.isEmpty else {
            cachedFindKey = nil
            cachedFindResult = .empty
            if !activeFindResult.matches.isEmpty || !activeFindResult.query.isEmpty {
                activeFindResult = .empty
            }
            activeFindThreadId = threadId
            if !activeFindQuery.isEmpty {
                activeFindQuery = ""
            }
            onComplete(.empty)
            return
        }
        let key = CodeThreadFindCacheKey(
            threadId: threadId,
            messagesRevision: messagesRevision,
            hidingMessageId: hidingMessageId,
            normalizedQuery: normalized
        )
        if cachedFindKey == key {
            let hit = cachedFindResult
            if activeFindResult != hit {
                activeFindResult = hit
            }
            activeFindThreadId = threadId
            activeFindQuery = normalized
            onComplete(hit)
            return
        }
        findSearchTask = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMs))
                guard !Task.isCancelled else { return }
            }
            let computed = await Task.detached(priority: .userInitiated) {
                CodeThreadFind.search(messages: messages, query: normalized)
            }.value
            guard !Task.isCancelled, let self, self.findSearchGeneration == generation else { return }
            self.cachedFindKey = key
            self.cachedFindResult = computed
            self.activeFindResult = computed
            self.activeFindThreadId = threadId
            self.activeFindQuery = normalized
            self.findSearchTask = nil
            onComplete(computed)
        }
    }
}

/// Bounded `@MainActor` memo cache for `turnSeconds` (ISO8601 date parsing) and `markdownImageHints`
/// inside `assistantTurn`, preventing redundant regex & date parsing on SwiftUI body evaluations.
@MainActor
private final class CodeAssistantTurnMemoCache {
    static let shared = CodeAssistantTurnMemoCache()

    private struct DurationKey: Hashable {
        let replyId: String
        let replyCreatedAt: String
        let previousId: String
        let previousCreatedAt: String
    }

    private struct ImageHintKey: Hashable {
        let messageId: String
        let contentUTF8Count: Int
        let blocksCount: Int
        let lastBlockId: String
    }

    private var durations: [DurationKey: Int?] = [:]
    private var durationOrder: [DurationKey] = []
    private var imageHints: [ImageHintKey: [String: CodeTurnImageSupport.MarkdownImageHint]] = [:]
    private var imageHintOrder: [ImageHintKey] = []
    private let capacity = 256

    func turnSeconds(reply: CodeMessage, previous: CodeMessage?) -> Int? {
        guard let previous, previous.role == "user" else { return nil }
        let key = DurationKey(
            replyId: reply.id,
            replyCreatedAt: reply.createdAt,
            previousId: previous.id,
            previousCreatedAt: previous.createdAt
        )
        if let cached = durations[key] {
            return cached
        }
        let value: Int?
        if let start = MorphPalette.parseDate(previous.createdAt),
           let end = MorphPalette.parseDate(reply.createdAt) {
            value = Int(end.timeIntervalSince(start))
        } else {
            value = nil
        }
        durations[key] = value
        durationOrder.append(key)
        if durationOrder.count > capacity {
            let evicted = durationOrder.removeFirst()
            durations.removeValue(forKey: evicted)
        }
        return value
    }

    func markdownImageHints(for message: CodeMessage) -> [String: CodeTurnImageSupport.MarkdownImageHint] {
        let blocks = message.blocks ?? []
        guard !blocks.isEmpty else { return [:] }
        let key = ImageHintKey(
            messageId: message.id,
            contentUTF8Count: message.content.utf8.count,
            blocksCount: blocks.count,
            lastBlockId: blocks.last?.id ?? ""
        )
        if let cached = imageHints[key] {
            return cached
        }
        let computed = CodeTurnImageSupport.markdownImageHints(for: message.content, blocks: blocks)
        imageHints[key] = computed
        imageHintOrder.append(key)
        if imageHintOrder.count > capacity {
            let evicted = imageHintOrder.removeFirst()
            imageHints.removeValue(forKey: evicted)
        }
        return computed
    }
}

/// Isolated leaf copy button so toggling `copiedMessageId` never invalidates the message row or list.
private struct MorphCodeCopyMessageButton: View {
    let interaction: MorphCodePaneInteraction
    let messageId: String
    let onCopy: () -> Void

    var body: some View {
        let copied = interaction.copiedMessageId == messageId
        Button(action: onCopy) {
            MorphLucideIcon(copied ? .check : .copy, size: 14)
        }
        .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
        .help(copied ? L("Copied") : L("Copy"))
        .accessibilityLabel(copied ? L("Copied") : L("Copy"))
    }
}

/// Isolated leaf edit button observing `box.hasLiveRun` so starting/ending a turn never invalidates historical user rows.
private struct MorphCodeEditButtonScope: View {
    let box: CodeThreadBox?
    let isReadOnly: Bool
    let onEdit: () -> Void

    var body: some View {
        if !isReadOnly, !(box?.hasLiveRun ?? false) {
            Button(action: onEdit) {
                MorphLucideIcon(.pencil, size: 14)
            }
            .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
            .help(L("Edit__v2"))
            .accessibilityLabel(L("Edit__v2"))
        }
    }
}

/// Isolated context-menu Edit item observing `box.hasLiveRun` without invalidating historical user rows.
private struct MorphCodeEditMenuButton: View {
    let box: CodeThreadBox?
    let isReadOnly: Bool
    let onEdit: () -> Void

    var body: some View {
        if !isReadOnly, !(box?.hasLiveRun ?? false) {
            Button(L("Edit__v2"), action: onEdit)
        }
    }
}

/// Isolated leaf Reapply button observing `box.hasLiveRun` without invalidating historical system rows.
private struct MorphCodeReapplyButtonScope: View {
    let box: CodeThreadBox?
    let onReapply: () -> Void

    var body: some View {
        if !(box?.hasLiveRun ?? false) {
            Button(action: onReapply) {
                HStack(spacing: 4) {
                    MorphLucideIcon(.redo, size: 12)
                    Text(L("Reapply"))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary)
                }
                .foregroundStyle(AnymorphColor.fgQuaternary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
        }
    }
}

/// Isolated leaf Revert button observing `box.hasLiveRun` without invalidating historical assistant Markdown turns.
private struct MorphCodeRevertButtonScope: View {
    let box: CodeThreadBox?
    let onRevert: () -> Void

    var body: some View {
        if !(box?.hasLiveRun ?? false) {
            Button(action: onRevert) {
                MorphLucideIcon(.undo, size: 14)
            }
            .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
            .help(L("Revert Files"))
            .accessibilityLabel(L("Revert Files"))
        }
    }
}

/// Isolates `box.hasLiveRun` observation around the latest reply's Plan mode review bar.
private struct MorphCodePlanReviewBarScope<Content: View>: View {
    let box: CodeThreadBox?
    @ViewBuilder let content: () -> Content

    var body: some View {
        if !(box?.hasLiveRun ?? false) {
            content()
        }
    }
}

/// Isolates `expandedApprovalDetailIds` observation so expanding command/diff details never invalidates the row or list.
private struct MorphCodeApprovalDetailsScope: View {
    let interaction: MorphCodePaneInteraction
    let cardKey: String
    let command: String
    let diff: String

    var body: some View {
        let detailsExpanded = interaction.expandedApprovalDetailIds.contains(cardKey)
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(AnymorphMotion.base) {
                    if detailsExpanded {
                        interaction.expandedApprovalDetailIds.remove(cardKey)
                    } else {
                        interaction.expandedApprovalDetailIds.insert(cardKey)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(L("Show Details"))
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                    CodeDisclosureChevron(expanded: detailsExpanded)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)

            if detailsExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    if !command.isEmpty {
                        MorphCodeApprovalPreviewView(text: command, language: "shell", maxHeight: 160)
                            .equatable()
                    }
                    if !diff.isEmpty {
                        MorphCodeApprovalPreviewView(text: diff, language: "diff", maxHeight: 260)
                            .equatable()
                    }
                }
            }
        }
    }
}

/// Isolates `feedbackApprovalId` observation so toggling denial feedback never invalidates the message row or list.
private struct MorphCodeApprovalFeedbackScope<Content: View>: View {
    let interaction: MorphCodePaneInteraction
    let approvalId: String
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        let isProvidingFeedback = interaction.feedbackApprovalId == approvalId
        Group {
            content(isProvidingFeedback)
        }
        .animation(AnymorphMotion.fast, value: isProvidingFeedback)
    }
}

/// Standalone inline prompt editor owning its own draft state and native text view so editing a request
/// never invalidates the rest of the conversation list.
private struct MorphCodePromptEditorView: View {
    let message: CodeMessage
    let changedFiles: Int
    let box: CodeThreadBox?
    let isReadOnly: Bool
    let isCompactWidth: Bool
    let onCancel: () -> Void
    let onResend: (_ prompt: String, _ quotes: [CodeQuote], _ restoreFiles: Bool) -> Void

    @State private var draft: String
    @State private var quotes: [CodeQuote]
    @State private var restoresFiles = false
    @State private var isFocused = false

    init(
        message: CodeMessage,
        changedFiles: Int,
        box: CodeThreadBox?,
        isReadOnly: Bool,
        isCompactWidth: Bool,
        onCancel: @escaping () -> Void,
        onResend: @escaping (_ prompt: String, _ quotes: [CodeQuote], _ restoreFiles: Bool) -> Void
    ) {
        self.message = message
        self.changedFiles = changedFiles
        self.box = box
        self.isReadOnly = isReadOnly
        self.isCompactWidth = isCompactWidth
        self.onCancel = onCancel
        self.onResend = onResend
        _draft = State(initialValue: message.content)
        _quotes = State(initialValue: message.quotes)
    }

    var body: some View {
        let canEdit = !isReadOnly && !(box?.hasLiveRun ?? false)
        let canResend = draft.hasNonWhitespaceContent || !quotes.isEmpty
        VStack(alignment: .trailing, spacing: 10) {
            if !quotes.isEmpty {
                MorphComposerQuoteTray(quotes: quotes) { quote in
                    quotes.removeAll { $0.id == quote.id }
                }
            }
            MorphComposerTextInput(
                text: $draft,
                placeholder: L("Request"),
                isFocused: $isFocused,
                maxLines: 12,
                minHeight: 24,
                keys: MorphComposerKeyHandlers(
                    submit: { if canResend && canEdit { submitResend() } },
                    escape: { onCancel(); return true }
                )
            )
            .padding(.horizontal, 15)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.round, style: .continuous)
                    .fill(AnymorphColor.bgGrouped)
            )
            .overlay(
                RoundedRectangle(cornerRadius: AnymorphRadius.round, style: .continuous)
                    .strokeBorder(AnymorphColor.strokeStrongHairline, lineWidth: 1)
            )
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    if changedFiles > 0 {
                        Toggle(L("Also revert files"), isOn: $restoresFiles)
                            .toggleStyle(AnymorphSwitchStyle())
                        Text(L("Also revert files (%@) to before this request", changedFiles))
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Button(L("Cancel"), action: onCancel)
                        .anymorphButton(size: .md, appearance: .ghost)
                    Button(L("Resend"), action: submitResend)
                        .anymorphButton(size: .md, appearance: .solid)
                        .disabled(!canResend || !canEdit)
                }
                VStack(alignment: .trailing, spacing: 8) {
                    if changedFiles > 0 {
                        HStack(spacing: 8) {
                            Toggle(L("Also revert files"), isOn: $restoresFiles)
                                .toggleStyle(AnymorphSwitchStyle())
                                .labelsHidden()
                            Text(L("Also revert files (%@) to before this request", changedFiles))
                                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                            Spacer(minLength: 0)
                        }
                    }
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        Button(L("Cancel"), action: onCancel)
                            .anymorphButton(size: .md, appearance: .ghost)
                        Button(L("Resend"), action: submitResend)
                            .anymorphButton(size: .md, appearance: .solid)
                            .disabled(!canResend || !canEdit)
                    }
                }
            }
            Text(L("Messages after this request will be removed, and the run will restart from your edited message."))
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
        }
        .frame(maxWidth: 660, alignment: .trailing)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, isCompactWidth ? 16 : 60)
        .onAppear { isFocused = true }
    }

    private func submitResend() {
        let edited = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !edited.isEmpty || !quotes.isEmpty else { return }
        onResend(edited, quotes, restoresFiles && changedFiles > 0)
    }
}

/// Equatable, syntax-cached preview for approval commands and diffs, capped to 400 lines / 64 KB before lexing.
private struct MorphCodeApprovalPreviewView: View, Equatable {
    let text: String
    let language: String
    let maxHeight: CGFloat

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.language == rhs.language && lhs.maxHeight == rhs.maxHeight
    }

    private static func cappedPreviewText(_ raw: String, maxLines: Int = 400, maxUTF8Bytes: Int = 65_536) -> String {
        guard raw.utf8.count > maxUTF8Bytes || ComposerTextMetrics.exceedsLineCount(raw, maxLines: maxLines) else {
            return raw
        }
        var newlines = 0
        var bytes = 0
        var idx = raw.utf8.startIndex
        while idx < raw.utf8.endIndex {
            if raw.utf8[idx] == 0x0A {
                newlines += 1
                if newlines >= maxLines {
                    break
                }
            }
            bytes += 1
            if bytes >= maxUTF8Bytes {
                break
            }
            idx = raw.utf8.index(after: idx)
        }
        let end = idx.samePosition(in: raw) ?? raw.endIndex
        return String(raw[..<end])
    }

    var body: some View {
        let capped = Self.cappedPreviewText(text)
        let cached = SyntaxHighlightCache.shared.tokenizeWithMetrics(capped, language: language)
        let isDiff = language == "diff"
        let needsHorizontal = isDiff && MorphMarkdownLayout.codeBlockNeedsHorizontalScroll(
            metrics: cached.metrics,
            fontSize: 12,
            availableWidth: 680
        )
        CodeBoundedScrollWell(maxHeight: maxHeight, horizontalScroll: needsHorizontal) {
            MorphCodeLines(lines: cached.lines, showsLineNumbers: false, wraps: !isDiff, tintsDiffLines: isDiff)
                .padding(.vertical, 8)
                .textSelection(.enabled)
        }
    }
}

private struct MorphCodeRejectionField: View {
    let onSubmit: (String) -> Void
    let onCancel: () -> Void
    @State private var text = ""
    @State private var isFocused = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            MorphComposerTextInput(
                text: $text,
                placeholder: L("Reason for denying or alternative approach (optional)"),
                isFocused: $isFocused,
                maxLines: 4,
                minHeight: 20,
                keys: MorphComposerKeyHandlers(
                    submit: { onSubmit(text) },
                    escape: { onCancel(); return true }
                )
            )
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                    .fill(AnymorphColor.bgSubtle)
            )
            HStack(spacing: 8) {
                Button {
                    onSubmit(text)
                } label: {
                    Text(L("Deny__v2"))
                        .frame(maxWidth: .infinity)
                }
                .anymorphButton(size: .md, appearance: .solid)
                Button(action: onCancel) {
                    Text(L("Cancel"))
                        .frame(maxWidth: .infinity)
                }
                .anymorphButton(size: .md, appearance: .secondary)
            }
        }
        .onAppear { isFocused = true }
    }
}

/// Sibling container hosting `MorphMacWarmDeck` OUTSIDE `MorphCodeWorkspaceView`'s `workspaceLifecycle` and
/// `workspaceChrome` so thread switches never propagate parent `EnvironmentValues` or `NSHostingView.layout()`
/// into mounted warm conversation panes.
private struct MorphCodeMacDeckShell: View {
    @Bindable var state: MorphAppState
    let topInset: CGFloat
    @State private var deckController = MorphMacWarmDeckController()

    var body: some View {
        MorphCodeOverviewLayoutContainer(state: state, topInset: topInset) {
            ZStack {
                AnymorphColor.bgBase
                MorphMacWarmDeck(controller: deckController)
                    .equatable()
                MorphCodeWorkspaceView(
                    state: state,
                    topInset: topInset,
                    externalMacWarmDeckController: deckController
                )
            }
        }
    }
}

/// Imperative controller driving `MorphMacWarmDeckNSView` directly from `.onChange` so `MorphMacWarmDeck`
/// itself stays `Equatable`-constant across warm switches and never triggers `PlatformViewHost.updateEnvironment`
/// (which would otherwise re-layout `SelectionOverlay` and `TextRenderer` inside every mounted child `NSHostingView`).
@MainActor
private final class MorphMacWarmDeckController {
    private weak var deckView: MorphMacWarmDeckNSView?
    private var pendingSync: (() -> Void)?
    private var isVisible = true
    private var latestComposerBottomInset: CGFloat = 0

    func attach(_ view: MorphMacWarmDeckNSView) {
        deckView = view
        view.setDeckVisible(isVisible)
        if latestComposerBottomInset > 0.5 {
            view.updateComposerBottomInset(latestComposerBottomInset)
        }
        if let pending = pendingSync {
            pendingSync = nil
            pending()
        }
    }

    func setDeckVisible(_ visible: Bool) {
        isVisible = visible
        deckView?.setDeckVisible(visible)
    }

    func sync(
        activeThreadId: String,
        mountedIds: [String],
        composerBottomInset: CGFloat,
        isReadOnly: Bool,
        makePane: @escaping (String) -> AnyView
    ) {
        let effectiveInset = CGFloat(
            MacWarmDeckLayoutPolicy.resolvedSyncBottomInset(
                reportedInset: Double(composerBottomInset),
                latestObservedInset: Double(latestComposerBottomInset),
                isReadOnly: isReadOnly
            )
        )
        if let deckView {
            deckView.sync(
                activeThreadId: activeThreadId,
                mountedIds: mountedIds,
                composerBottomInset: effectiveInset,
                makePane: makePane
            )
        } else {
            pendingSync = { [weak self] in
                guard let self else { return }
                let resolvedInset = CGFloat(
                    MacWarmDeckLayoutPolicy.resolvedSyncBottomInset(
                        reportedInset: Double(composerBottomInset),
                        latestObservedInset: Double(self.latestComposerBottomInset),
                        isReadOnly: isReadOnly
                    )
                )
                self.deckView?.sync(
                    activeThreadId: activeThreadId,
                    mountedIds: mountedIds,
                    composerBottomInset: resolvedInset,
                    makePane: makePane
                )
            }
        }
    }

    func updateComposerBottomInset(_ inset: CGFloat) {
        latestComposerBottomInset = inset
        deckView?.updateComposerBottomInset(inset)
    }

    func prune(keeping mountedIds: [String], active activeThreadId: String) {
        deckView?.prune(keeping: mountedIds, active: activeThreadId)
    }
}

/// Hosts each warm thread conversation inside its own isolated `NSHostingView` and switches threads via
/// non-animated `alphaValue` + `layer.zPosition` + custom `hitTest`/`accessibilityChildren` routing rather than
/// SwiftUI `.opacity(0)`/`.zIndex(...)` or AppKit `NSView.isHidden`.
private struct MorphMacWarmDeck: NSViewRepresentable, Equatable {
    let controller: MorphMacWarmDeckController

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.controller === rhs.controller
    }

    func makeNSView(context: Context) -> MorphMacWarmDeckNSView {
        let view = MorphMacWarmDeckNSView()
        controller.attach(view)
        return view
    }

    func updateNSView(_ nsView: MorphMacWarmDeckNSView, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MorphMacWarmDeckNSView, context: Context) -> CGSize? {
        CGSize(
            width: proposal.width ?? nsView.bounds.width,
            height: proposal.height ?? nsView.bounds.height
        )
    }
}

private final class MorphMacWarmDeckNSView: NSView {
    /// Parks inactive warm panes far outside the visible viewport while preserving their exact `bounds.size`,
    /// so AppKit never leaks inactive `NSTrackingArea`s (`.pointerStyle`, `.onHover`, tooltips) or hit targets
    /// over non-interactive areas like dividers without incurring `NSView.isHidden` hide/unhide relayout cost.
    private static let parkedOrigin = NSPoint(x: -100_000, y: 0)

    private var hostsByThreadId: [String: NSHostingView<AnyView>] = [:]
    private var mediaVisibilityByThreadId: [String: MorphCodeMediaVisibility] = [:]
    private var currentActiveId: String?
    private var pendingEvictions: [String: DispatchWorkItem] = [:]
    private var composerBottomInset: CGFloat = 0
    private var isDeckVisible = true

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func targetFrame(for threadId: String) -> NSRect {
        if isDeckVisible && threadId == currentActiveId {
            return bounds
        }
        return NSRect(origin: Self.parkedOrigin, size: bounds.size)
    }

    func setDeckVisible(_ visible: Bool) {
        guard isDeckVisible != visible else { return }
        isDeckVisible = visible
        if let currentActiveId {
            mediaVisibilityByThreadId[currentActiveId]?.isVisible = visible
        }
        if !visible, let responder = window?.firstResponder as? NSView, responder.isDescendant(of: self) {
            window?.makeFirstResponder(nil)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.opacity = visible ? 1 : 0
        if let activeId = currentActiveId, let activeHost = hostsByThreadId[activeId] {
            let nextFrame = targetFrame(for: activeId)
            if activeHost.frame != nextFrame {
                activeHost.frame = nextFrame
            }
        }
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isDeckVisible,
              let activeId = currentActiveId,
              let activeHost = hostsByThreadId[activeId],
              !activeHost.isHidden else {
            return nil
        }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        return activeHost.hitTest(local)
    }

    // Absorb clicks on non-interactive spots (such as dividers) inside the active warm pane so they never
    // bubble up through the outer NSHostingView into keep-alive sibling layers.
    override func mouseDown(with event: NSEvent) {
        if !isDeckVisible {
            super.mouseDown(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if !isDeckVisible {
            super.mouseUp(with: event)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        if !isDeckVisible {
            super.rightMouseDown(with: event)
        }
    }

    override func rightMouseUp(with event: NSEvent) {
        if !isDeckVisible {
            super.rightMouseUp(with: event)
        }
    }

    override func accessibilityChildren() -> [Any]? {
        guard isDeckVisible,
              let activeId = currentActiveId,
              let activeHost = hostsByThreadId[activeId],
              !activeHost.isHidden else {
            return []
        }
        return [activeHost]
    }

    private var resolvedBottomEdgeInsets: NSEdgeInsets {
        let extraBottom = CGFloat(
            MacWarmDeckLayoutPolicy.additionalBottomInset(
                placement: .siblingOutsideSafeArea,
                composerSafeAreaBottom: Double(composerBottomInset),
                hostBottomSafeArea: Double(safeAreaInsets.bottom)
            )
        )
        return NSEdgeInsets(top: 0, left: 0, bottom: extraBottom, right: 0)
    }

    override func layout() {
        super.layout()
        guard let activeId = currentActiveId, let activeHost = hostsByThreadId[activeId] else { return }
        let insets = resolvedBottomEdgeInsets
        let nextFrame = targetFrame(for: activeId)
        if activeHost.frame != nextFrame {
            activeHost.frame = nextFrame
        }
        if abs(activeHost.additionalSafeAreaInsets.bottom - insets.bottom) > 0.5 {
            activeHost.additionalSafeAreaInsets = insets
        }
    }

    func sync(
        activeThreadId: String,
        mountedIds: [String],
        composerBottomInset: CGFloat,
        makePane: (String) -> AnyView
    ) {
        let insetChanged = abs(self.composerBottomInset - composerBottomInset) > 0.5
        self.composerBottomInset = composerBottomInset

        if let pending = pendingEvictions.removeValue(forKey: activeThreadId) {
            pending.cancel()
        }

        let insets = resolvedBottomEdgeInsets

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if hostsByThreadId[activeThreadId] == nil {
            let visibility = MorphCodeMediaVisibility(isVisible: false)
            mediaVisibilityByThreadId[activeThreadId] = visibility
            let host = NSHostingView(rootView: AnyView(makePane(activeThreadId)
                .environment(\.morphMacCodeMediaVisibility, visibility)))
            host.sizingOptions = []
            host.translatesAutoresizingMaskIntoConstraints = true
            host.autoresizingMask = []
            host.wantsLayer = true
            host.frame = isDeckVisible ? bounds : NSRect(origin: Self.parkedOrigin, size: bounds.size)
            host.additionalSafeAreaInsets = insets
            host.isHidden = false
            host.layer?.opacity = 1
            host.layer?.zPosition = 1
            addSubview(host)
            hostsByThreadId[activeThreadId] = host
        }

        if currentActiveId != activeThreadId {
            if let prevId = currentActiveId, let prevHost = hostsByThreadId[prevId] {
                mediaVisibilityByThreadId[prevId]?.isVisible = false
                if let responder = window?.firstResponder as? NSView, responder.isDescendant(of: prevHost) {
                    window?.makeFirstResponder(nil)
                }
                prevHost.layer?.opacity = 0
                prevHost.layer?.zPosition = 0
                let parked = NSRect(origin: Self.parkedOrigin, size: bounds.size)
                if prevHost.frame != parked {
                    prevHost.frame = parked
                }
            }
            currentActiveId = activeThreadId
            mediaVisibilityByThreadId[activeThreadId]?.isVisible = isDeckVisible
            if let nextHost = hostsByThreadId[activeThreadId] {
                if nextHost.isHidden {
                    nextHost.isHidden = false
                }
                nextHost.layer?.opacity = 1
                nextHost.layer?.zPosition = 1
                let activeFrame = targetFrame(for: activeThreadId)
                if nextHost.frame != activeFrame {
                    nextHost.frame = activeFrame
                }
                if abs(nextHost.additionalSafeAreaInsets.bottom - insets.bottom) > 0.5 {
                    nextHost.additionalSafeAreaInsets = insets
                }
            }
        } else if insetChanged, let activeHost = hostsByThreadId[activeThreadId] {
            if abs(activeHost.additionalSafeAreaInsets.bottom - insets.bottom) > 0.5 {
                activeHost.additionalSafeAreaInsets = insets
            }
        }

        prune(keeping: mountedIds, active: activeThreadId)
        CATransaction.commit()
    }

    func updateComposerBottomInset(_ inset: CGFloat) {
        guard abs(composerBottomInset - inset) > 0.5 else { return }
        composerBottomInset = inset
        guard let activeId = currentActiveId, let activeHost = hostsByThreadId[activeId] else { return }
        let insets = resolvedBottomEdgeInsets
        if abs(activeHost.additionalSafeAreaInsets.bottom - insets.bottom) > 0.5 {
            activeHost.additionalSafeAreaInsets = insets
        }
    }

    func prune(keeping mountedIds: [String], active activeThreadId: String) {
        // Hide evicted panes immediately and defer NSView teardown past the switch frame so AppKit's
        // `_removeFromKeyViewLoop` never stalls the newly selected thread's first paint.
        let keepSet = Set(mountedIds)
        let parked = NSRect(origin: Self.parkedOrigin, size: bounds.size)
        for (tid, host) in hostsByThreadId where !keepSet.contains(tid) && tid != activeThreadId {
            host.layer?.opacity = 0
            host.layer?.zPosition = 0
            if host.frame != parked {
                host.frame = parked
            }
            guard pendingEvictions[tid] == nil else { continue }
            let work = DispatchWorkItem { [weak self, weak host] in
                guard let self else { return }
                self.pendingEvictions.removeValue(forKey: tid)
                guard self.currentActiveId != tid, let host else { return }
                host.removeFromSuperview()
                if self.hostsByThreadId[tid] === host {
                    self.hostsByThreadId.removeValue(forKey: tid)
                    self.mediaVisibilityByThreadId.removeValue(forKey: tid)
                }
            }
            pendingEvictions[tid] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
        }
    }
}

@MainActor
private enum MorphMacWarmPaneEnv {
    /// Constant `OpenURLAction` shielding child `NSHostingView` subtrees (`Text`, `SelectionOverlay`,
    /// `ShapeStyledDisplayList`) from parent-window `EnvironmentValues.openURL` churn on thread switches.
    static let stableOpenURL = OpenURLAction { _ in .systemAction }
}

private struct MorphMacWarmPaneHost<Content: View>: View {
    let windowVisibility: MorphWindowVisibility?
    let paneVisibility: MorphTabPaneVisibility?
    let content: () -> Content

    var body: some View {
        content()
            .background(AnymorphColor.bgBase)
            // Keep `additionalSafeAreaInsets.bottom` for the floating composer while exempting the top edge from
            // AppKit's `.hiddenTitleBar` safe area so scrolled content reaches `y = 0` behind the header fade.
            .ignoresSafeArea(.container, edges: .top)
            .environment(\.morphWindowVisibility, windowVisibility)
            .environment(\.morphTabPaneVisibility, paneVisibility)
            .environment(\.openURL, MorphMacWarmPaneEnv.stableOpenURL)
    }
}

/// Reference-backed wrapper for `MorphBoundedKeepAliveDeck` so LRU recency updates on warm thread revisits
/// never publish a SwiftUI state mutation when `mountedKeys` is unchanged.
@MainActor
@Observable
private final class MorphWarmDeckStore {
    @ObservationIgnored private var deck: MorphBoundedKeepAliveDeck<String>
    private(set) var mountedKeys: [String]

    init(capacity: Int) {
        self.deck = MorphBoundedKeepAliveDeck(capacity: capacity)
        self.mountedKeys = []
    }

    func effectiveMountedKeys(active: String) -> [String] {
        if mountedKeys.contains(active) {
            return mountedKeys
        }
        return mountedKeys + [active]
    }

    func recordVisit(_ key: String) {
        deck.recordVisit(key)
        if mountedKeys != deck.mountedKeys {
            mountedKeys = deck.mountedKeys
        }
    }

    func prune(keeping validKeys: Set<String>, active: String?) {
        deck.prune(keeping: validKeys, active: active)
        if mountedKeys != deck.mountedKeys {
            mountedKeys = deck.mountedKeys
        }
    }
}

/// Off-`@Observable` per-pane scroll state tracker so capturing reading position never triggers SwiftUI redraws.
@MainActor
private final class CodeThreadScrollTracker {
    /// Caps persisted/restored render windows when pinned to bottom so reopening a 300-message thread
    /// never eagerly mounts all historical Markdown rows.
    static let maxPinnedRestoredLimit = 36

    var isPinnedToBottom: Bool
    var offsetY: CGFloat
    var anchorMessageId: String?
    var visibleMessageLimit: Int
    var didRestoreInitialPosition = false
    var isRestoring = false

    static func initialLimit(from saved: CodeThreadScrollState?) -> Int {
        guard let saved else {
            return CodeMessageRenderWindow.defaultInitialLimit
        }
        let target = saved.isPinnedToBottom
            ? min(saved.visibleMessageLimit, maxPinnedRestoredLimit)
            : saved.visibleMessageLimit
        return max(CodeMessageRenderWindow.defaultInitialLimit, target)
    }

    init(initial: CodeThreadScrollState?) {
        self.isPinnedToBottom = initial?.isPinnedToBottom ?? true
        self.offsetY = initial?.offsetY ?? 0
        self.anchorMessageId = initial?.anchorMessageId
        self.visibleMessageLimit = Self.initialLimit(from: initial)
    }

    func snapshot() -> CodeThreadScrollState {
        let persistedLimit = isPinnedToBottom
            ? max(CodeMessageRenderWindow.defaultInitialLimit, min(visibleMessageLimit, Self.maxPinnedRestoredLimit))
            : max(CodeMessageRenderWindow.defaultInitialLimit, visibleMessageLimit)
        return CodeThreadScrollState(
            isPinnedToBottom: isPinnedToBottom,
            offsetY: offsetY,
            anchorMessageId: isPinnedToBottom ? nil : anchorMessageId,
            visibleMessageLimit: persistedLimit
        )
    }
}

/// Zero-AttributeGraph AppKit scroll position observer & restorer for macOS warm panes: records scroll offset
/// on live-scroll end and view teardown, and restores saved scroll offset when remounted after warm-deck eviction.
private struct MorphMacCodeScrollPersistenceBridge: NSViewRepresentable {
    let threadId: String
    let tracker: CodeThreadScrollTracker
    let onPauseFollow: () -> Void
    let onSave: (CodeThreadScrollState) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.configure(threadId: threadId, tracker: tracker, onPauseFollow: onPauseFollow, onSave: onSave)
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.configure(threadId: threadId, tracker: tracker, onPauseFollow: onPauseFollow, onSave: onSave)
    }

    static func dismantleNSView(_ nsView: ObserverView, coordinator: ()) {
        nsView.captureAndDetach()
    }

    @MainActor
    final class ObserverView: NSView {
        private var threadId: String = ""
        private var tracker: CodeThreadScrollTracker?
        private var onPauseFollow: (() -> Void)?
        private var onSave: ((CodeThreadScrollState) -> Void)?
        private weak var scrollView: NSScrollView?
        private var endLiveObserver: NSObjectProtocol?
        private var restoreTask: Task<Void, Never>?

        func configure(
            threadId: String,
            tracker: CodeThreadScrollTracker,
            onPauseFollow: @escaping () -> Void,
            onSave: @escaping (CodeThreadScrollState) -> Void
        ) {
            self.threadId = threadId
            self.tracker = tracker
            self.onPauseFollow = onPauseFollow
            self.onSave = onSave
            attachIfNeeded()
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            attachIfNeeded()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                captureAndSave()
            } else {
                attachIfNeeded()
            }
        }

        private func attachIfNeeded() {
            guard scrollView == nil else { return }
            guard let sv = enclosingScrollView ?? findAncestorScrollView() else { return }
            scrollView = sv
            endLiveObserver = NotificationCenter.default.addObserver(
                forName: NSScrollView.didEndLiveScrollNotification,
                object: sv,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.captureAndSave()
                }
            }
            scheduleRestoreIfNeeded(on: sv)
        }

        private func findAncestorScrollView() -> NSScrollView? {
            var cursor = superview
            while let current = cursor {
                if let sv = current as? NSScrollView {
                    return sv
                }
                cursor = current.superview
            }
            return nil
        }

        private func scheduleRestoreIfNeeded(on sv: NSScrollView) {
            guard let tracker,
                  !tracker.didRestoreInitialPosition,
                  !tracker.isPinnedToBottom,
                  tracker.offsetY > 1 else {
                return
            }
            tracker.didRestoreInitialPosition = true
            tracker.isRestoring = true
            onPauseFollow?()
            let savedY = tracker.offsetY
            restoreTask?.cancel()
            restoreTask = Task { @MainActor [weak self, weak sv] in
                for _ in 0..<4 {
                    await Task.yield()
                    guard !Task.isCancelled, let sv, let doc = sv.documentView else { return }
                    let clip = sv.contentView
                    let insets = sv.contentInsets
                    let minY = -insets.top
                    let maxY = max(minY, doc.bounds.height - clip.bounds.height + insets.bottom)
                    if maxY > minY + 1 {
                        let targetY = min(maxY, max(minY, savedY - insets.top))
                        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: targetY))
                        sv.reflectScrolledClipView(clip)
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(16))
                }
                self?.tracker?.isRestoring = false
            }
        }

        func captureAndSave() {
            guard let tracker, !tracker.isRestoring, !threadId.isEmpty,
                  let sv = scrollView, let doc = sv.documentView else { return }
            let clip = sv.contentView
            let insets = sv.contentInsets
            let minY = -insets.top
            let maxY = max(minY, doc.bounds.height - clip.bounds.height + insets.bottom)
            let currentY = clip.bounds.origin.y
            let normalizedOffset = max(0, currentY + insets.top)
            let distanceFromBottom = max(0, maxY - currentY)
            tracker.offsetY = normalizedOffset
            tracker.isPinnedToBottom = distanceFromBottom <= 48
            onSave?(tracker.snapshot())
        }

        func captureAndDetach() {
            restoreTask?.cancel()
            restoreTask = nil
            captureAndSave()
            if let obs = endLiveObserver {
                NotificationCenter.default.removeObserver(obs)
                endLiveObserver = nil
            }
            scrollView = nil
        }
    }
}

/// Per-thread conversation scroll container keyed by `threadId`. Giving each opened thread its own `ScrollView`,
/// `ScrollPosition`, tail render window, and `MorphConversationScroll` state keeps warm threads instant to revisit
/// while capping cold opens to the recent viewport-filling tail and preserving scroll state across warm-deck evictions.
private struct MorphCodeThreadScrollView<Content: View>: View {
    private struct TurnTrackerSyncKey: Equatable {
        let messagesRevision: Int
        let count: Int
        let firstId: String?
        let lastId: String?
        let lastIsLive: Bool
        let topClearance: CGFloat
    }

    let threadId: String
    let isActive: Bool
    var scrollScope: MorphConversationScrollScope = .codePrimary
    var isActiveCheck: (() -> Bool)? = nil
    var topIndicatorInset: CGFloat = 0
    var initialScrollState: CodeThreadScrollState? = nil
    var onSaveScrollState: ((CodeThreadScrollState) -> Void)? = nil
    var onLiveScrollChange: ((Bool) -> Void)? = nil
    let messageIdsProvider: () -> [String]
    let firstMessageIdProvider: () -> String?
    let submitScrollTrigger: Int
    let activeFindMatch: CodeThreadFindMatch?
    let activeFindFocusToken: Int
    let olderAnchorRequest: MorphCodeOlderAnchorRequest?
    var quoteJumpRequest: MorphCodeQuoteJumpRequest? = nil
    var onTapToClearQuoteHighlight: (() -> Void)? = nil
    var turnTrackerEnabled: Bool = false
    var turnTrackerEntries: [CodeTurnTrackerEntry] = []
    var turnTrackerMessagesRevision: Int = 0
    var turnTrackerTopClearance: CGFloat = 18
    var hasMoreFromServer: Bool = false
    var isLoadingOlder: Bool = false
    var liveReplyPreviewProvider: () -> String? = { nil }
    var historicalReplyPreviewProvider: (CodeTurnTrackerEntry) -> String? = { $0.replyPreview }
    var onLoadOlderFromServer: ((String?) -> Void)? = nil
    @ViewBuilder let content: (_ visibleLimit: Int, _ revealLocalOlder: @escaping (String?) -> Void, _ expandForServerLoad: @escaping () -> Void) -> Content
    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    @State private var visibleMessageLimit: Int
    @State private var pauseFollowTrigger = 0
    @State private var scrollTracker: CodeThreadScrollTracker
    @State private var turnTrackerCoordinator = MorphCodeTurnTrackerCoordinator()

    init(
        threadId: String,
        isActive: Bool,
        scrollScope: MorphConversationScrollScope = .codePrimary,
        isActiveCheck: (() -> Bool)? = nil,
        topIndicatorInset: CGFloat = 0,
        initialScrollState: CodeThreadScrollState? = nil,
        onSaveScrollState: ((CodeThreadScrollState) -> Void)? = nil,
        onLiveScrollChange: ((Bool) -> Void)? = nil,
        messageIdsProvider: @escaping () -> [String],
        firstMessageIdProvider: @escaping () -> String?,
        submitScrollTrigger: Int,
        activeFindMatch: CodeThreadFindMatch?,
        activeFindFocusToken: Int,
        olderAnchorRequest: MorphCodeOlderAnchorRequest?,
        quoteJumpRequest: MorphCodeQuoteJumpRequest? = nil,
        onTapToClearQuoteHighlight: (() -> Void)? = nil,
        turnTrackerEnabled: Bool = false,
        turnTrackerEntries: [CodeTurnTrackerEntry] = [],
        turnTrackerMessagesRevision: Int = 0,
        turnTrackerTopClearance: CGFloat = 18,
        hasMoreFromServer: Bool = false,
        isLoadingOlder: Bool = false,
        liveReplyPreviewProvider: @escaping () -> String? = { nil },
        historicalReplyPreviewProvider: @escaping (CodeTurnTrackerEntry) -> String? = { $0.replyPreview },
        onLoadOlderFromServer: ((String?) -> Void)? = nil,
        @ViewBuilder content: @escaping (_ visibleLimit: Int, _ revealLocalOlder: @escaping (String?) -> Void, _ expandForServerLoad: @escaping () -> Void) -> Content
    ) {
        self.threadId = threadId
        self.isActive = isActive
        self.scrollScope = scrollScope
        self.isActiveCheck = isActiveCheck
        self.topIndicatorInset = topIndicatorInset
        self.initialScrollState = initialScrollState
        self.onSaveScrollState = onSaveScrollState
        self.onLiveScrollChange = onLiveScrollChange
        self.messageIdsProvider = messageIdsProvider
        self.firstMessageIdProvider = firstMessageIdProvider
        self.submitScrollTrigger = submitScrollTrigger
        self.activeFindMatch = activeFindMatch
        self.activeFindFocusToken = activeFindFocusToken
        self.olderAnchorRequest = olderAnchorRequest
        self.quoteJumpRequest = quoteJumpRequest
        self.onTapToClearQuoteHighlight = onTapToClearQuoteHighlight
        self.turnTrackerEnabled = turnTrackerEnabled
        self.turnTrackerEntries = turnTrackerEntries
        self.turnTrackerMessagesRevision = turnTrackerMessagesRevision
        self.turnTrackerTopClearance = turnTrackerTopClearance
        self.hasMoreFromServer = hasMoreFromServer
        self.isLoadingOlder = isLoadingOlder
        self.liveReplyPreviewProvider = liveReplyPreviewProvider
        self.historicalReplyPreviewProvider = historicalReplyPreviewProvider
        self.onLoadOlderFromServer = onLoadOlderFromServer
        self.content = content
        let initialLimit = CodeThreadScrollTracker.initialLimit(from: initialScrollState)
        _visibleMessageLimit = State(initialValue: initialLimit)
        _scrollTracker = State(initialValue: CodeThreadScrollTracker(initial: initialScrollState))
    }

    private var currentlyActive: Bool {
        isActive && (isActiveCheck?() ?? true)
    }

    private func persistCurrentScrollState() {
        guard !threadId.isEmpty else { return }
        scrollTracker.visibleMessageLimit = visibleMessageLimit
        onSaveScrollState?(scrollTracker.snapshot())
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                content(
                    visibleMessageLimit,
                    { firstMessageId in
                        pauseFollowTrigger += 1
                        let ids = messageIdsProvider()
                        let next = CodeMessageRenderWindow.nextLimit(
                            currentLimit: visibleMessageLimit,
                            totalCount: ids.count
                        )
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) {
                            visibleMessageLimit = next
                        }
                        scrollTracker.visibleMessageLimit = next
                        scrollTracker.anchorMessageId = firstMessageId
                        scrollTracker.isPinnedToBottom = false
                        onSaveScrollState?(scrollTracker.snapshot())
                        if let firstMessageId {
                            Task { @MainActor in
                                await Task.yield()
                                var anchorTx = Transaction()
                                anchorTx.disablesAnimations = true
                                withTransaction(anchorTx) {
                                    proxy.scrollTo(firstMessageId, anchor: .top)
                                }
                            }
                        }
                    },
                    {
                        pauseFollowTrigger += 1
                        let ids = messageIdsProvider()
                        let next = max(visibleMessageLimit, ids.count) + 80
                        visibleMessageLimit = next
                        scrollTracker.visibleMessageLimit = next
                        scrollTracker.isPinnedToBottom = false
                        onSaveScrollState?(scrollTracker.snapshot())
                    }
                )
                .environment(\.morphMacTurnTrackerCoordinator, turnTrackerEnabled ? turnTrackerCoordinator : nil)
                .background {
                    ZStack {
                        MorphMacCodeScrollPersistenceBridge(
                            threadId: threadId,
                            tracker: scrollTracker,
                            onPauseFollow: { pauseFollowTrigger += 1 },
                            onSave: { saved in onSaveScrollState?(saved) }
                        )
                        if turnTrackerEnabled {
                            MorphMacTurnTrackerScrollBridge(coordinator: turnTrackerCoordinator)
                        }
                    }
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                }
            }
            .contentMargins(.top, topIndicatorInset, for: .scrollIndicators)
            .morphConversationScroll(
                $scrollPosition,
                conversationID: threadId,
                animatedScrollTrigger: submitScrollTrigger,
                pauseFollowTrigger: pauseFollowTrigger,
                isActive: isActive,
                scope: scrollScope,
                isActiveCheck: isActiveCheck,
                restoreOffsetProvider: nil,
                onScrollStateChange: nil,
                onLiveScrollChange: onLiveScrollChange
            )
            .overlay {
                if turnTrackerEnabled && (!turnTrackerEntries.isEmpty || hasMoreFromServer) {
                    let syncKey = TurnTrackerSyncKey(
                        messagesRevision: turnTrackerMessagesRevision,
                        count: turnTrackerEntries.count,
                        firstId: turnTrackerEntries.first?.userMessageId,
                        lastId: turnTrackerEntries.last?.userMessageId,
                        lastIsLive: turnTrackerEntries.last?.isLive ?? false,
                        topClearance: turnTrackerTopClearance
                    )
                    MorphCodeTurnTrackerOverlay(
                        entries: turnTrackerEntries,
                        coordinator: turnTrackerCoordinator,
                        topClearance: turnTrackerTopClearance,
                        hasMoreFromServer: hasMoreFromServer,
                        isLoadingOlder: isLoadingOlder,
                        isActive: isActive,
                        isActiveCheck: isActiveCheck,
                        liveReplyPreviewProvider: liveReplyPreviewProvider,
                        historicalReplyPreviewProvider: historicalReplyPreviewProvider,
                        onSelectTurn: { entry in
                            turnTrackerCoordinator.scrollToTurn(
                                turnId: entry.userMessageId,
                                topClearance: turnTrackerTopClearance,
                                pauseFollow: {
                                    pauseFollowTrigger += 1
                                    scrollTracker.isPinnedToBottom = false
                                },
                                expandRenderWindow: {
                                    let expanded = expandRenderWindowIfNeeded(for: entry.userMessageId)
                                    if expanded {
                                        scrollTracker.visibleMessageLimit = visibleMessageLimit
                                        onSaveScrollState?(scrollTracker.snapshot())
                                    }
                                    return expanded
                                },
                                fallbackScrollTo: { targetId in
                                    withAnimation(AnymorphMotion.base) {
                                        proxy.scrollTo(targetId, anchor: .top)
                                    }
                                }
                            )
                        },
                        onLoadOlderFromServer: {
                            let ids = messageIdsProvider()
                            let hiddenLocalCount = max(0, ids.count - visibleMessageLimit)
                            if hiddenLocalCount == 0 {
                                pauseFollowTrigger += 1
                                let next = max(visibleMessageLimit, ids.count) + 80
                                visibleMessageLimit = next
                                scrollTracker.visibleMessageLimit = next
                                scrollTracker.isPinnedToBottom = false
                                onSaveScrollState?(scrollTracker.snapshot())
                                onLoadOlderFromServer?(ids.first)
                            } else {
                                onLoadOlderFromServer?(nil)
                            }
                        }
                    )
                    .onChange(of: syncKey, initial: true) { _, _ in
                        turnTrackerCoordinator.updateConfiguration(
                            entries: turnTrackerEntries,
                            topClearance: turnTrackerTopClearance,
                            isActiveCheck: isActiveCheck
                        )
                    }
                }
            }
            .onChange(of: isActive) { wasActive, nowActive in
                if wasActive && !nowActive {
                    persistCurrentScrollState()
                }
            }
            .onDisappear {
                persistCurrentScrollState()
            }
            .onChange(of: activeFindFocusToken) { _, token in
                guard currentlyActive, token > 0, let match = activeFindMatch else { return }
                revealFindMatch(match, proxy: proxy)
            }
            .onChange(of: quoteJumpRequest) { _, request in
                guard let request, request.threadId == threadId else { return }
                if let location = request.location {
                    revealQuoteLocation(location, proxy: proxy)
                } else {
                    reveal(request.messageId, anchor: .top, proxy: proxy)
                }
            }
            .onChange(of: olderAnchorRequest) { _, request in
                guard currentlyActive, let request, request.threadId == threadId else { return }
                pauseFollowTrigger += 1
                proxy.scrollTo(request.messageId, anchor: .top)
            }
        }
    }

    private func expandRenderWindowIfNeeded(for messageId: String) -> Bool {
        let ids = messageIdsProvider()
        guard let idx = ids.firstIndex(of: messageId) else { return false }
        let needed = CodeMessageRenderWindow.limitToInclude(
            index: idx,
            totalCount: ids.count,
            currentLimit: visibleMessageLimit
        )
        guard needed > visibleMessageLimit else { return false }
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            visibleMessageLimit = needed
        }
        return true
    }

    /// Scrolls to a specific Find occurrence, widening the rendered window first if needed.
    /// `MorphSelectableMarkdownTextView` and `MorphSelectableCodeTextView` center exact glyph rects.
    private func revealFindMatch(_ match: CodeThreadFindMatch, proxy: ScrollViewProxy) {
        pauseFollowTrigger += 1
        _ = expandRenderWindowIfNeeded(for: match.messageId)
    }

    /// Scrolls to a specific quoted passage, widening the rendered window first if needed.
    /// `MorphMarkdownHostView` performs the exact glyph-rect scroll and selects the passage.
    private func revealQuoteLocation(_ location: CodeQuoteLocation, proxy: ScrollViewProxy) {
        pauseFollowTrigger += 1
        _ = expandRenderWindowIfNeeded(for: location.messageId)
    }

    /// Scrolls to a message, first widening the rendered window to include it, and stops following the bottom.
    private func reveal(_ messageId: String, anchor: UnitPoint, proxy: ScrollViewProxy) {
        pauseFollowTrigger += 1
        _ = expandRenderWindowIfNeeded(for: messageId)
        Task { @MainActor in
            await Task.yield()
            withAnimation(AnymorphMotion.base) {
                proxy.scrollTo(messageId, anchor: anchor)
            }
        }
    }
}

final class MorphFindNSTextField: NSTextField {
    var onFocusChange: ((Bool) -> Void)?
    private var hoverTrackingArea: NSTrackingArea?
    private var cursorPolicy = MacOverlayCursorPolicy()

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            onFocusChange?(true)
        }
        return ok
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            cursorPolicy.resetOwnership()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func addCursorRect(_ rect: NSRect, cursor object: NSCursor) {
        // Legacy cursor rects ignore same-window SwiftUI overlays; tracking area enforces hit-testing.
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func cursorUpdate(with event: NSEvent) {
        applyHoverCursor(for: event, eventKind: .cursorUpdate)
    }

    override func mouseMoved(with event: NSEvent) {
        applyHoverCursor(for: event, eventKind: .mouseMoved)
    }

    override func mouseExited(with event: NSEvent) {
        applyHoverCursor(for: event, eventKind: .mouseExited)
        super.mouseExited(with: event)
    }

    private func applyHoverCursor(for event: NSEvent, eventKind: MacOverlayCursorPolicy.EventKind) {
        let hit = morphTopmostHitView(atWindowPoint: event.locationInWindow)
        let isTopmost = hit.map { $0 === self || $0.isDescendant(of: self) } ?? false
        let currentMatches = MorphMacCursorOcclusion.currentCursorMatches(cursorPolicy.appliedCursor)
        let decision = cursorPolicy.evaluateManagedCursor(
            event: eventKind,
            isTopmostHitTarget: isTopmost,
            desiredCursor: .iBeam,
            hitTargetOwnsNativeCursor: MorphMacCursorOcclusion.viewOwnsNativeCursor(hit),
            currentCursorMatchesApplied: currentMatches
        )
        switch decision {
        case .apply(let cursor):
            MorphMacCursorOcclusion.nsCursor(for: cursor).set()
        case .resetToArrow:
            NSCursor.arrow.set()
        case .ignore:
            break
        }
    }
}

/// AppKit single-line search field for macOS find bars:
/// preserves IME composition (Korean 2-Set), selects all text on ⌘F refocus, distinguishes itself from
/// document/conversation text views during selection capture, and supports Return / Shift+Return / Up / Down / Esc.
struct MorphFindBarTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusSeq: Int
    let onFocusChange: (Bool) -> Void
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onClose: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> MorphFindNSTextField {
        let field = MorphFindNSTextField(string: text)
        context.coordinator.lastSyncedText = text
        field.identifier = MorphMarkdownNSTextView.findBarFieldIdentifier
        field.placeholderString = placeholder
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: AnymorphTypeScale.callout.size, weight: .regular)
        field.textColor = NSColor(AnymorphColor.fgPrimary)
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.cell?.lineBreakMode = .byClipping
        field.delegate = context.coordinator
        field.onFocusChange = { [weak coordinator = context.coordinator] focused in
            coordinator?.parent.onFocusChange(focused)
        }
        return field
    }

    func updateNSView(_ field: MorphFindNSTextField, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.lastSyncedText != text {
            let hasMarked = (field.currentEditor() as? NSTextView)?.hasMarkedText() == true
            if !hasMarked {
                context.coordinator.lastSyncedText = text
                if field.stringValue != text {
                    field.stringValue = text
                }
            }
        }
        if field.placeholderString != placeholder {
            field.placeholderString = placeholder
        }
        if focusSeq != context.coordinator.lastHandledFocusSeq {
            context.coordinator.lastHandledFocusSeq = focusSeq
            context.coordinator.focusAndSelectAll(field)
        }
    }

    static func dismantleNSView(_ nsView: MorphFindNSTextField, coordinator: Coordinator) {
        coordinator.parent.onFocusChange(false)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: MorphFindBarTextField
        var lastHandledFocusSeq = -1
        var lastSyncedText = ""

        init(_ parent: MorphFindBarTextField) {
            self.parent = parent
        }

        func focusAndSelectAll(_ field: NSTextField) {
            DispatchQueue.main.async { [weak field] in
                guard let field, let window = field.window else { return }
                if window.firstResponder !== field.currentEditor() {
                    window.makeFirstResponder(field)
                }
                field.currentEditor()?.selectAll(nil)
            }
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            parent.onFocusChange(true)
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            parent.onFocusChange(false)
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let raw = field.stringValue
            let next = ComposerTextMetrics.sanitizedSingleLineQuery(raw, maxLength: 500)
            if next != raw {
                field.stringValue = next
            }
            lastSyncedText = next
            if parent.text != next {
                parent.text = next
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() {
                return false
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onClose()
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let isShift = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
                if isShift {
                    parent.onPrevious()
                } else {
                    parent.onNext()
                }
                return true
            }
            if commandSelector == #selector(NSResponder.moveUp(_:)) {
                parent.onPrevious()
                return true
            }
            if commandSelector == #selector(NSResponder.moveDown(_:)) {
                parent.onNext()
                return true
            }
            return false
        }
    }
}

/// Isolates `@Observable` property reads inside `content` into its own SwiftUI observation scope so composer
/// keystrokes and attachment/popover changes do not re-evaluate the conversation scroll view.
private struct MorphCodeObservationBoundary<Content: View>: View {
    private let content: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        content()
    }
}

private extension View {
    /// Shows another thread's content at once. An animation running in the same update, such as the archived banner's
    /// or the queue's, would otherwise fade the previous thread's conversation, banner or queued requests out over the
    /// new thread's. Animations inside, such as a live turn's, stay off for that update too.
    func withoutAnimationOnThreadSwitch(_ threadId: String?) -> some View {
        transaction(value: threadId) { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }
}

/// Lightweight O(1)-comparable key for a thread's historical message list. Intentionally excludes `isActive`,
/// streaming token entries, and transient per-button UI states (copy/approval disclosure/feedback) so warm thread
/// switches, 30fps live deltas, and leaf interactions skip message-list diffing completely.
private struct MorphCodeMessageListKey: Equatable {
    let threadId: String?
    let messagesRevision: Int
    let visibleLimit: Int
    let hidingMessageId: String?
    let hasLiveRun: Bool
    let runningRequestId: String?
    let runningRequestPending: Bool
    let hasMoreFromServer: Bool
    let isLoadingOlder: Bool
    let isPlanMode: Bool
    let hasPendingPlanApproval: Bool
    let isCompactWidth: Bool
    let approvalSignature: [String]
    let editingMessageId: String?
    let findQuery: String
    let activeFindMatchId: String?
    let findFocusToken: Int
    let findAlwaysCenter: Bool
    let quoteJumpMessageId: String?
    let quoteJumpSeq: Int
    let scheduleCount: Int
    let modelCatalogCount: Int
}

/// Equatable boundary around a thread's historical message list.
private struct MorphCodeMessageListView<Content: View>: View, Equatable {
    let key: MorphCodeMessageListKey
    let content: () -> Content

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.key == rhs.key
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
    }
}

/// O(1) structural fingerprint of a `CodeMessage` so SwiftUI diffing never performs byte-by-byte deep
/// `CodeMessage ==` across 300+ historical messages.
private struct CodeMessageFingerprint: Equatable {
    let id: String
    let role: String
    let contentUTF8Count: Int
    let contentHeadHash: UInt64
    let blocksCount: Int
    let lastBlockId: String?
    let lastBlockStatus: String?
    let checkpointId: String?
    let revertOf: String?
    let scheduleId: String?
    let fileChangesCount: Int
    let referencesCount: Int
    let accessMode: CodeAccessMode?
    let createdAt: String
    let hasImages: Bool
    let hasQuotes: Bool

    init(_ msg: CodeMessage) {
        self.id = msg.id
        self.role = msg.role
        let utf8 = msg.content.utf8
        let total = utf8.count
        self.contentUTF8Count = total
        var hash: UInt64 = 14_695_981_039_346_656_037
        let headCount = min(64, total)
        var idx = utf8.startIndex
        for _ in 0..<headCount {
            hash ^= UInt64(utf8[idx])
            hash &*= 1_099_511_628_211
            idx = utf8.index(after: idx)
        }
        if total > 64 {
            let tailCount = min(64, total - 64)
            var tailIdx = utf8.index(utf8.endIndex, offsetBy: -tailCount)
            for _ in 0..<tailCount {
                hash ^= UInt64(utf8[tailIdx])
                hash &*= 1_099_511_628_211
                tailIdx = utf8.index(after: tailIdx)
            }
        }
        self.contentHeadHash = hash
        let blocks = msg.blocks ?? []
        self.blocksCount = blocks.count
        let last = blocks.last
        self.lastBlockId = last?.id
        self.lastBlockStatus = last?.status
        self.checkpointId = msg.checkpointId
        self.revertOf = msg.revertOf
        self.scheduleId = msg.scheduleId
        self.fileChangesCount = msg.fileChanges?.count ?? 0
        self.referencesCount = msg.references?.count ?? 0
        self.accessMode = msg.accessMode
        self.createdAt = msg.createdAt
        var foundImage = false
        var foundQuote = false
        for blk in blocks {
            if !foundImage && (blk.kind == "image" || blk.artifactKind == "image") {
                foundImage = true
            }
            if !foundQuote && blk.kind == "quote" {
                foundQuote = true
            }
            if foundImage && foundQuote { break }
        }
        self.hasImages = foundImage
        self.hasQuotes = foundQuote
    }
}

/// O(1)-comparable key for a single stored message row inside `MorphCodeWorkspaceView`.
/// Excludes global `canEdit`, `isCopied`, and approval expand/feedback states (which live in leaf scopes)
/// so starting/ending turns or clicking row actions never invalidates historical Markdown rows.
private struct MorphCodeMessageRowKey: Equatable {
    let fingerprint: CodeMessageFingerprint
    let previousCreatedAt: String?
    let isLatestReply: Bool
    let isEditing: Bool
    let findState: CodeMessageFindState?
    let quoteJumpTarget: CodeMessageQuoteJumpTarget?
    let canBranch: Bool
    let canRevertEligible: Bool
    let isPlanMode: Bool
    let hasPendingPlanApproval: Bool
    let isCompactWidth: Bool
    let approvalStates: [String]
    let scheduleTitle: String?
}

/// Skips re-evaluating unchanged historical message rows while live-run ticks arrive.
private struct MorphCodeMessageRowView<Content: View>: View, Equatable {
    let key: MorphCodeMessageRowKey
    let content: () -> Content

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.key == rhs.key
    }

    var body: some View {
        content()
    }
}

/// Quiet monochrome sync pill shown in header bars while a thread with existing messages or a live turn is syncing updates.
struct MorphCodeInlineSyncIndicator: View {
    @Bindable var state: MorphAppState
    var threadId: String? = nil
    var floating: Bool = false
    @State private var delayedVisible = false

    private var resolvedThreadId: String? {
        if let threadId { return threadId }
        guard state.codeDestination == .threads else { return nil }
        return state.selectedCodeThreadId
    }

    private var indicator: (label: String, immediate: Bool)? {
        guard let tid = resolvedThreadId else { return nil }
        let box = state.codeThreadBox(for: tid)
        let _ = box.messagesRevision
        let run = box.liveRun
        let hidingId = run?.pendingPrompt != nil ? run?.submittedMessageId : nil
        let hasMessages: Bool
        if let hidingId {
            hasMessages = state.unobservedCodeMessages(for: tid).contains { $0.id != hidingId }
        } else {
            hasMessages = state.hasUnobservedCodeMessages(for: tid)
        }
        let presentation = CodeThreadSyncPresentation.resolve(
            hasMessages: hasMessages,
            hasActiveRun: run != nil,
            isLoading: box.isLoadingMessages,
            hasSyncedOnce: box.hasSyncedOnce,
            loadError: box.loadError,
            source: CodeThreadSyncSource.resolve(isLocalThread: box.isLocal, isMacOS: true)
        )
        guard case .inlineSyncing(let source, let immediate) = presentation else { return nil }
        return (source.inlineSyncLabel, immediate)
    }

    private var taskId: String {
        guard let indicator else { return "idle" }
        return "\(resolvedThreadId ?? "")|\(indicator.label)|\(indicator.immediate)"
    }

    var body: some View {
        if let indicator {
            ZStack {
                if indicator.immediate || delayedVisible {
                    if floating {
                        HStack {
                            Spacer(minLength: 0)
                            pill(label: indicator.label)
                            Spacer(minLength: 0)
                        }
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    } else {
                        pill(label: indicator.label)
                            .transition(.opacity)
                    }
                } else {
                    Color.clear.frame(width: 0, height: 0)
                }
            }
            .animation(AnymorphMotion.fast, value: indicator.immediate || delayedVisible)
            .task(id: taskId) {
                if indicator.immediate {
                    delayedVisible = true
                    return
                }
                delayedVisible = false
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled else { return }
                delayedVisible = true
            }
            .onDisappear {
                delayedVisible = false
            }
        }
    }

    @ViewBuilder
    private func pill(label: String) -> some View {
        let content = HStack(spacing: 5) {
            MorphSyncIcon(size: floating ? 11 : 10.5, color: AnymorphColor.fgSecondary)
            MorphShimmerText(label, scale: floating ? .footnote : .caption, weight: .emphasis)
        }
        .padding(.horizontal, floating ? 11 : 9)
        .frame(height: floating ? 26 : 24)

        Group {
            if floating {
                content
                    .morphFloatingGlass(.capsule, in: Capsule())
            } else {
                content
                    .background(Capsule().fill(AnymorphColor.bgSubtle))
                    .overlay(Capsule().strokeBorder(AnymorphColor.strokeLight, lineWidth: 1))
            }
        }
        .fixedSize()
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
    }
}

/// Isolates `codeDestination` observation off `MorphCodeWorkspaceView.body` so switching destinations
/// never re-evaluates the hidden Code workspace or its composer.
private struct CodeWorkspaceVisibilityObserver: View {
    @Bindable var state: MorphAppState
    let onChange: (Bool) -> Void

    var body: some View {
        let isVisible = state.codeDestination == .threads
        Color.clear
            .onChange(of: isVisible) { _, next in
                onChange(next)
            }
    }
}

/// Manages a `CodeLiveRun` visibility observation token for bound secondary windows and side chats so their
/// active streams stay at 30fps even when the main window is focused on a different thread.
@MainActor
private final class CodeBoundLiveRunObservationToken {
    private weak var observedRun: CodeLiveRun?

    func sync(run: CodeLiveRun?, active: Bool) {
        let target = active ? run : nil
        guard observedRun !== target else { return }
        observedRun?.endVisibleObservation()
        observedRun = target
        target?.beginVisibleObservation()
    }

    func release() {
        observedRun?.endVisibleObservation()
        observedRun = nil
    }
}

private struct CodeBoundLiveRunVisibilityObserver: View {
    let box: CodeThreadBox
    let isActive: Bool
    @State private var token = CodeBoundLiveRunObservationToken()

    var body: some View {
        let run = box.liveRun
        let runId = run?.launchId
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onAppear {
                token.sync(run: run, active: isActive)
            }
            .onChange(of: runId) { _, _ in
                token.sync(run: box.liveRun, active: isActive)
            }
            .onChange(of: isActive) { _, active in
                token.sync(run: box.liveRun, active: active)
            }
            .onDisappear {
                token.release()
            }
    }
}
