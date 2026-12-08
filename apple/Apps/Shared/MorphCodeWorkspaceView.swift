import SwiftUI
import UniformTypeIdentifiers
import WebKit
import MorphCore
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
import PhotosUI
#endif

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
                MorphCodeWorkspaceView(state: state, topInset: topInset)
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
    #if os(iOS)
    /// The bottom safe area under the composer: the home indicator's strip, or the keyboard while it is up.
    @State private var bottomSafeArea: CGFloat = 0
    @Environment(\.morphComposerRestingGap) private var composerRestingGap
    #endif
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @State private var copiedMessageId: String?
    @State private var openedFile: MorphFileItem?
    @State private var lightboxImage: MorphLightboxImageItem?
    @State private var showFileImporter = false
    #if os(iOS)
    @State private var showPhotoPicker = false
    @State private var showCameraPicker = false
    @State private var photoSelection: [PhotosPickerItem] = []
    #endif
    /// Approval cards whose raw command/diff preview disclosure is expanded.
    @State private var expandedApprovalDetailIds: Set<String> = []
    /// A drag carrying images is over the workspace, or over the composer's field, which takes drops itself.
    @State private var isWorkspaceDropTargeted = false
    @State private var isFieldDropTargeted = false
    /// The `@` mention at the caret, while its popover is open.
    @State private var activeMention: MorphComposerMention?
    /// Set while the composer's text changes because a mention was completed, so the completion opens no popover.
    @State private var isApplyingMention = false
    @State private var popoverHighlightedIndex = 0
    /// Increments on each prompt submission so the scroll view glides upward smoothly instead of snapping.
    @State private var submitScrollTrigger = 0
    /// Anchors the scroll position to the previously-oldest message after prepending an older history page.
    @State private var olderAnchorRequest: MorphCodeOlderAnchorRequest?
    /// The request open for editing in place, its text and whether sending it puts the files back first.
    @State private var editingMessageId: String?
    @State private var editingText = ""
    @State private var editRestoresFiles = false
    /// The queued request open for editing and its text.
    @State private var editingQueueItemId: String?
    @State private var editingQueueText = ""
    /// The reply whose file changes wait for the member to confirm the revert.
    @State private var revertCandidate: CodeMessage?
    /// The match the ⌘F find bar is on, an index into the matching messages.
    @State private var findMatchIndex = 0
    @FocusState private var isFindFieldFocused: Bool
    /// The approval whose rejection reason field is open, its text, and whether the field has focus.
    @State private var feedbackApprovalId: String?
    @State private var approvalFeedback = ""
    @FocusState private var isRejectionFieldFocused: Bool
    /// Where ↑ ↓ stand in the sent-request history (0 is the latest), and the unsent text ↑ first stepped away from.
    @State private var promptHistoryIndex: Int? = nil
    @State private var promptHistorySavedDraft: String = ""
    /// Set while the composer's text changes because history filled it, so the change keeps the history position.
    @State private var isApplyingHistory = false
    @State private var voiceDictator = MorphVoiceDictator()
    /// A window bound to one thread keeps its own composer, mirrored into that thread's saved draft.
    @State private var boundComposerText = ""
    @State private var boundAttachments: [CodeImageAttachment] = []
    @State private var boundProcessingImages = 0
    /// It picks its own model, effort and permission mode too, starting from the thread's.
    @State private var boundModel = "auto"
    @State private var boundEffort: CodeReasoningEffort = .medium
    @State private var boundAccessMode: CodeAccessMode = .defaultPermissions

    /// The thread a secondary window shows regardless of the sidebar's selection; nil for the main window.
    public let boundThreadId: String?

    static let columnWidth: CGFloat = 920

    #if os(macOS)
    static let horizontalPadding: CGFloat = 28
    #else
    static let horizontalPadding: CGFloat = 14
    #endif

    /// - Parameter boundThreadId: Binds the view to one thread, as a secondary window does: it shows that thread
    ///   whatever the sidebar selects, keeps its own composer, model, effort and permission mode, and sends straight
    ///   to it. Nil follows the selection.
    public init(state: MorphAppState, topInset: CGFloat = 0, boundThreadId: String? = nil) {
        self.state = state
        self.topInset = topInset
        self.boundThreadId = boundThreadId
    }

    private var activeThread: CodeThread? {
        if let boundThreadId {
            return state.codeThreads.first { $0.id == boundThreadId }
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
        true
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

    /// Sync state for the open thread: centered canvas sync while empty, quiet header/composer sync indicator while
    /// refreshing or hydrating history behind a live turn, or centered error retry when an uncached fetch fails.
    private var syncPresentation: CodeThreadSyncPresentation {
        guard let threadId = activeThread?.id else { return .none }
        return CodeThreadSyncPresentation.resolve(
            hasMessages: !shownMessages.isEmpty,
            hasActiveRun: activeRun != nil,
            isLoading: state.codeLoadingMessageThreadIds.contains(threadId),
            hasSyncedOnce: state.codeSyncedMessageThreadIds.contains(threadId),
            loadError: state.codeMessageLoadErrorByThread[threadId],
            source: state.codeThreadSyncSource(for: threadId)
        )
    }

    /// No thread opened yet.
    private var isConversationEmpty: Bool {
        activeThread == nil && activeRun == nil
    }

    /// Loads an image or a file of the open thread, from this Mac or the server.
    private var activeFileLoader: (String) async -> Data? {
        let projectId = activeProject?.id
        let threadId = activeThread?.id
        let isLocal = isActiveThreadLocal
        return { source in
            await state.loadCodeFileData(source: source, projectId: projectId, threadId: threadId, isLocal: isLocal)
        }
    }

    /// A phone leaves the file path out of an image card's header so the title keeps the room.
    private var showsImagePath: Bool {
        #if os(iOS)
        horizontalSizeClass != .compact
        #else
        true
        #endif
    }

    /// Opens `path:line` from answers and steps in the reader, for the open thread's project. A path inside the
    /// thread's worktree or the project's folder becomes relative to it, the way the reader loads files.
    private var openFileLocationAction: MorphOpenFileLocationAction? {
        guard let projectId = activeProject?.id else { return nil }
        let threadId = activeThread?.id
        let roots = [activeThread?.worktreePath, activeProject?.workspacePath]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        let state = state
        let identity = "\(projectId)|\(threadId ?? "")|\(roots.joined(separator: "\n"))"
        return MorphOpenFileLocationAction(identity: identity) { path, line in
            state.openCodeFileInReader(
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

    public var body: some View {
        workspaceLifecycle(workspaceChrome)
    }

    /// The conversation or the new-task home, with the find bar, the thread menu and the composer dock.
    private var workspaceChrome: some View {
        // `safeAreaInset(edge: .bottom)` asks its primary view for its minimum size on layout updates, which would
        // otherwise descend into the ScrollView's content and re-measure streaming text multiple times per delta.
        // An overlay over `Color.clear` takes the final bounds directly while still receiving the bottom safe-area inset.
        Color.clear
            .overlay {
                ZStack {
                    if isConversationEmpty {
                        emptyState
                            .transition(.asymmetric(
                                insertion: .opacity,
                                removal: reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -14))
                            ))
                    } else {
                        conversation
                            .transition(.asymmetric(
                                insertion: reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 14)),
                                removal: .opacity
                            ))
                    }
                }
                .animation(reduceMotion ? AnymorphMotion.fast : AnymorphMotion.submit, value: isConversationEmpty)
                .withoutAnimationOnThreadSwitch(activeThread?.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AnymorphColor.bgBase)
        .overlay(alignment: .top) {
            VStack(spacing: 6) {
                if let thread = activeThread, thread.isEffectivelyArchived || thread.isSnoozed {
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
        .animation(AnymorphMotion.fast, value: activeThread?.isEffectivelyArchived == true || activeThread?.isSnoozed == true)
        .onChange(of: state.isCodeThreadFindPresented) { _, presented in
            if presented {
                isFindFieldFocused = true
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            MorphCodeObservationBoundary {
                composerDock()
                    .onChange(of: composerText) { oldValue, newValue in
                        if isApplyingHistory {
                            isApplyingHistory = false
                        } else {
                            promptHistoryIndex = nil
                        }
                        updateMention(old: oldValue, new: newValue)
                    }
                    .modifier(BoundDraftSync(
                        isBound: boundThreadId != nil,
                        text: boundComposerText,
                        attachments: boundAttachments,
                        revision: boundDraftRevision,
                        persist: persistBoundDraft,
                        reload: loadBoundDraft
                    ))
            }
        }
        #if os(iOS)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomSafeArea = $0 }
        #endif
        .environment(\.morphOpenFileLocation, openFileLocationAction)
    }

    private var isCodeWorkspaceVisible: Bool {
        state.appMode == .code && state.codeDestination == .threads
    }

    private func syncWorkspaceVisibility(_ isVisible: Bool) {
        guard boundThreadId == nil else { return }
        state.isCodeThreadOnScreen = isVisible
        if isVisible {
            if let threadId = activeThread?.id {
                state.markCodeThreadReadIfViewing(threadId)
            }
        } else {
            voiceDictator.stop()
            composerFocused = false
        }
    }

    private func workspaceLifecycle(_ content: some View) -> some View {
        content
            // The open thread is on screen while this view is: beside the sidebar on a Mac.
            // A window bound to one thread leaves the main window's flag alone.
            .onAppear {
                if boundThreadId == nil {
                    state.isCodeThreadOnScreen = isCodeWorkspaceVisible
                }
            }
            .onDisappear {
                if boundThreadId == nil { state.isCodeThreadOnScreen = false }
                voiceDictator.stop()
            }
            .onChange(of: state.appMode) { _, _ in
                syncWorkspaceVisibility(isCodeWorkspaceVisible)
            }
            .onChange(of: state.codeDestination) { _, _ in
                syncWorkspaceVisibility(isCodeWorkspaceVisible)
            }
            .task(id: boundThreadId == nil ? "\(activeThread?.id ?? "")|\(state.localBridgeOnline)" : nil) {
                guard boundThreadId == nil, let threadId = activeThread?.id else { return }
                state.markCodeThreadReadIfViewing(threadId)
                let needsFetch = CodeThreadSyncPresentation.shouldFetchOnOpen(
                    hasMessages: !(state.codeMessagesByThread[threadId]?.isEmpty ?? true),
                    hasSyncedOnce: state.codeSyncedMessageThreadIds.contains(threadId),
                    hasLoadError: state.codeMessageLoadErrorByThread[threadId] != nil,
                    isLoading: state.codeLoadingMessageThreadIds.contains(threadId)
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
                let needsFetch = CodeThreadSyncPresentation.shouldFetchOnOpen(
                    hasMessages: !(state.codeMessagesByThread[boundThreadId]?.isEmpty ?? true),
                    hasSyncedOnce: state.codeSyncedMessageThreadIds.contains(boundThreadId),
                    hasLoadError: state.codeMessageLoadErrorByThread[boundThreadId] != nil,
                    isLoading: state.codeLoadingMessageThreadIds.contains(boundThreadId)
                )
                if needsFetch {
                    await state.hydrateAndLoadCodeMessages(threadId: boundThreadId)
                }
            }
            .onChange(of: activeThread?.unreadCount ?? 0) { _, unread in
                if let boundThreadId, unread > 0 {
                    state.markCodeThreadReadIfViewing(boundThreadId, allowBoundWindow: true)
                }
            }
            // Skills become / commands; a project brings its own.
            .task(id: activeProject?.id) {
                await state.refreshCodeSkills(projectId: activeProject?.id)
            }
            .morphFilePreview($openedFile, load: activeFileLoader) { message in
                state.showError(message)
            }
            .morphImagePreview($lightboxImage)
            .sheet(item: boundThreadId == nil ? $state.codePendingFileViewer : .constant(nil)) { request in
                fileReader(request)
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $showCameraPicker) {
                MorphCameraPicker { data in
                    if let data {
                        attachImages([.data(data, name: "camera-\(Int(Date().timeIntervalSince1970)).jpg")])
                    }
                }
                .ignoresSafeArea()
            }
            #endif
            #if os(macOS)
            .onKeyPress(characters: CharacterSet(charactersIn: "yYnN")) { press in
                guard !composerFocused, !isFindFieldFocused, feedbackApprovalId == nil,
                      let threadId = activeThread?.id,
                      let pending = activePendingApproval(for: threadId) else {
                    return .ignored
                }
                let ch = press.characters.lowercased()
                if ch == "y" {
                    Task { await state.decideCodeApproval(id: pending.id, decision: "allow_once", threadId: threadId) }
                    return .handled
                } else if ch == "n" {
                    Task { await state.decideCodeApproval(id: pending.id, decision: "denied", threadId: threadId) }
                    return .handled
                }
                return .ignored
            }
            #endif
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: Self.attachableTypes,
                allowsMultipleSelection: true
            ) { result in
                if case .success(let urls) = result {
                    attachFiles(urls)
                }
            }
            #if os(iOS)
            .photosPicker(isPresented: $showPhotoPicker, selection: $photoSelection, matching: .images)
            .onChange(of: photoSelection) { _, items in
                guard !items.isEmpty else { return }
                photoSelection = []
                attachPhotos(items)
            }
            #endif
            .onDrop(
                of: MorphImageDropDelegate.acceptedTypes,
                delegate: MorphImageDropDelegate(isTargeted: $isWorkspaceDropTargeted) { picked in
                    attachPicked(picked)
                }
            )
            .onChange(of: activeThread?.id) { _, _ in
                voiceDictator.stop()
                promptHistoryIndex = nil
            }
            .onChange(of: voiceDictator.errorMessage) { _, message in
                guard let message else { return }
                voiceDictator.errorMessage = nil
                state.showError(message)
            }
    }

    /// A file the conversation named, opened in the viewer (PDF, image, Quick Look, Markdown, HTML/SVG, or code).
    private func fileReader(_ request: CodeFileOpenRequest) -> some View {
        let name = (request.path as NSString).lastPathComponent
        let state = state
        let localURL = state.resolveLocalCodeFileURL(
            source: request.path,
            projectId: request.projectId,
            threadId: request.threadId,
            isLocal: request.isLocal
        )
        return MorphFileReader(
            file: MorphFileItem(
                id: request.id.uuidString,
                name: name.isEmpty ? request.path : name,
                path: request.path,
                mimeType: nil,
                text: nil,
                source: request.path,
                localURL: localURL
            ),
            load: { source in
                await state.loadCodeFileData(
                    source: source,
                    projectId: request.projectId,
                    threadId: request.threadId,
                    isLocal: request.isLocal
                )
            },
            initialLine: request.line
        )
    }

    // MARK: - ⌘F Find

    /// The messages holding the find bar's text, oldest first.
    private var findMatchIds: [String] {
        guard state.isCodeThreadFindPresented else { return [] }
        let query = state.codeThreadFindQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return messages.filter { $0.content.localizedCaseInsensitiveContains(query) }.map(\.id)
    }

    private var activeFindMatchId: String? {
        let ids = findMatchIds
        guard !ids.isEmpty else { return nil }
        return ids[min(max(0, findMatchIndex), ids.count - 1)]
    }

    /// Slim banner shown at the top of an archived or snoozed thread with a 1-click restore / unsnooze action.
    private func threadStateBanner(_ thread: CodeThread) -> some View {
        let isArchived = thread.isEffectivelyArchived
        return HStack(spacing: 10) {
            Image(systemName: isArchived ? "archivebox" : "moon.zzz")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(AnymorphColor.fgSecondary)
            Text(isArchived ? "보관된 스레드입니다. 메시지를 보내면 목록으로 자동 복원됩니다." : "나중에 보기로 보류 중인 스레드입니다.")
                .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgSecondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button(isArchived ? "목록으로 되돌리기" : "보류 해제") {
                Task {
                    if isArchived {
                        await state.archiveCodeThread(id: thread.id, archived: false)
                    } else {
                        await state.snoozeCodeThread(id: thread.id, until: nil)
                    }
                }
            }
            .morphPill(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: Self.columnWidth)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous)
                .fill(AnymorphColor.bgGrouped)
                .overlay(
                    RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous)
                        .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
                )
        )
    }

    private var findBar: some View {
        let ids = findMatchIds
        let hasQuery = !state.codeThreadFindQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let position = ids.isEmpty ? 0 : min(max(0, findMatchIndex), ids.count - 1) + 1
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(AnymorphColor.fgTertiary)
            TextField("대화에서 찾기", text: $state.codeThreadFindQuery)
                .textFieldStyle(.plain)
                .font(AnymorphFonts.font(.callout, weight: .base))
                .foregroundStyle(AnymorphColor.fgPrimary)
                .focused($isFindFieldFocused)
                .frame(minWidth: 150)
                .onSubmit { moveFindMatch(by: 1) }
                .onKeyPress(.escape) {
                    closeFind()
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    moveFindMatch(by: -1)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    moveFindMatch(by: 1)
                    return .handled
                }
            if hasQuery {
                Text("\(position)/\(ids.count)")
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                    .fixedSize()
            }
            findBarButton("chevron.up", label: "이전 결과", disabled: ids.isEmpty) { moveFindMatch(by: -1) }
            findBarButton("chevron.down", label: "다음 결과", disabled: ids.isEmpty) { moveFindMatch(by: 1) }
            findBarButton("xmark", label: "닫기 · Esc", disabled: false) { closeFind() }
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(height: 34)
        .frame(maxWidth: 420)
        .background(Capsule().fill(AnymorphColor.menuSurface))
        .overlay(Capsule().strokeBorder(AnymorphColor.menuStroke, lineWidth: 1))
        .shadow(color: AnymorphColor.composerShadow, radius: 10, y: 3)
        .onAppear { isFindFieldFocused = true }
        .onChange(of: state.codeThreadFindQuery) { _, _ in
            // A new search starts at the latest match, nearest to where the conversation is read.
            findMatchIndex = max(0, findMatchIds.count - 1)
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
        let count = findMatchIds.count
        guard count > 0 else { return }
        findMatchIndex = (min(max(0, findMatchIndex), count - 1) + delta + count) % count
    }

    private func closeFind() {
        state.isCodeThreadFindPresented = false
        isFindFieldFocused = false
        composerFocused = true
    }

    /// The quiet plate behind a message the find bar matched; the current match also gets a hairline.
    @ViewBuilder
    private func findHighlight(isMatch: Bool, isActive: Bool) -> some View {
        if isMatch {
            let shape = RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous)
            shape
                .fill(isActive ? AnymorphColor.bgSelected : AnymorphColor.bgSubtle)
                .overlay(shape.strokeBorder(isActive ? AnymorphColor.strokeStrong : Color.clear, lineWidth: 1))
                .padding(-8)
        }
    }

    // MARK: - Conversation (Document Flow)

    private var conversation: some View {
        let findMatches = Set(findMatchIds)
        let activeFindMatch = activeFindMatchId
        let shown = shownMessages
        let threadId = activeThread?.id
        let hasLiveRun = threadId.map { state.codeLiveRuns[$0] != nil } ?? (activeRun != nil)
        let hidingMessageId: String? = {
            if let tid = threadId, let run = state.codeLiveRuns[tid] {
                return run.pendingPrompt != nil ? run.submittedMessageId : nil
            }
            if boundThreadId == nil, let run = state.pendingDraftCodeRun {
                return run.pendingPrompt != nil ? run.submittedMessageId : nil
            }
            return nil
        }()
        // Codex keeps the actions under the latest answer in view while no turn runs.
        let latestReplyId = hasLiveRun ? nil : shown.last(where: { $0.role == "assistant" })?.id
        let messagesRevision = threadId.map { state.codeMessagesRevisionByThread[$0] ?? 0 } ?? 0
        let hasMoreFromServer = threadId.map { state.codeThreadHasMoreByThread[$0] == true } ?? false
        let approvalStates = threadId.map { tid in
            (state.codeApprovalsByThread[tid] ?? []).map { "\($0.id):\($0.status)" }
        } ?? []
        let canEdit = !hasLiveRun
        let isPlanMode = activeThread?.accessMode == .plan
        let hasPendingPlan = threadId.map { hasPendingPlanApproval(threadId: $0) } ?? false
        let modelOptions = state.availableCodeModels(forThreadId: threadId)
        let presentation = syncPresentation
        let hasLiveTail = hasLiveRun
            || (activeThread != nil && !(state.pendingCodeQuestionsByThread[activeThread!.id] ?? []).isEmpty)
        let hasTopBanner = activeThread.map { $0.isEffectivelyArchived || $0.isSnoozed } ?? false
        let messageIdsProvider: () -> [String] = {
            shown.map(\.id)
        }
        return MorphCodeThreadScrollView(
            threadId: threadId ?? "",
            isActive: true,
            messageIdsProvider: messageIdsProvider,
            submitScrollTrigger: submitScrollTrigger,
            activeFindMatch: activeFindMatch,
            olderAnchorRequest: olderAnchorRequest
        ) { visibleLimit, revealLocalOlder, expandForServerLoad in
            // Use an eager `VStack` rather than `LazyVStack` for the paginated conversation page (<= 80 messages
            // per fetch), capped initially by `CodeMessageRenderWindow` so cold opens render only the recent tail.
            // `MorphCodeMessageListView` skips re-diffing the entire historical list in O(1) via `messagesRevision`
            // while live turns stream.
            let listKey = MorphCodeMessageListKey(
                threadId: threadId,
                messagesRevision: messagesRevision,
                visibleLimit: visibleLimit,
                hidingMessageId: hidingMessageId,
                hasLiveRun: hasLiveRun,
                hasMoreFromServer: hasMoreFromServer,
                isLoadingOlder: state.isLoadingOlderCodeMessages,
                isPlanMode: isPlanMode,
                hasPendingPlanApproval: hasPendingPlan,
                isCompactWidth: isCompactWidth,
                approvalSignature: approvalStates,
                editingMessageId: editingMessageId,
                editingText: editingMessageId == nil ? "" : editingText,
                editRestoresFiles: editingMessageId == nil ? false : editRestoresFiles,
                copiedMessageId: copiedMessageId,
                findQuery: state.isCodeThreadFindPresented ? state.codeThreadFindQuery : "",
                activeFindMatch: activeFindMatch,
                expandedApprovalDetailIds: expandedApprovalDetailIds,
                feedbackApprovalId: feedbackApprovalId,
                approvalFeedback: feedbackApprovalId == nil ? "" : approvalFeedback,
                scheduleCount: state.codeSchedules.count,
                modelCatalogCount: modelOptions.count
            )
            VStack(alignment: .leading, spacing: 0) {
                MorphCodeMessageListView(key: listKey) {
                    let slice = CodeMessageRenderWindow.visibleSlice(from: shown, limit: visibleLimit)
                    let visibleMessages = Array(slice.visible)
                    let hiddenLocalCount = slice.hiddenCount
                    let revertTargets = shown.compactMap(\.revertOf)
                    let modelSwitches = CodeModelSwitch.switches(in: visibleMessages, options: modelOptions)
                    if let thread = activeThread, (hiddenLocalCount > 0 || hasMoreFromServer) {
                        olderMessagesButton(
                            threadId: thread.id,
                            firstMessageId: visibleMessages.first?.id,
                            hiddenLocalCount: hiddenLocalCount,
                            revealLocalOlder: revealLocalOlder,
                            expandForServerLoad: expandForServerLoad
                        )
                        .padding(.bottom, visibleMessages.isEmpty && !hasLiveTail ? 0 : 22)
                    }
                    ForEach(Array(visibleMessages.enumerated()), id: \.element.id) { index, msg in
                        let previous = index > 0 ? visibleMessages[index - 1] : (hiddenLocalCount > 0 ? shown[hiddenLocalCount - 1] : nil)
                        let isEditing = editingMessageId == msg.id
                        let isMatch = findMatches.contains(msg.id)
                        let isActiveMatch = msg.id == activeFindMatch
                        let scheduleTitle = msg.scheduleId.map { id in
                            state.codeSchedules.first { $0.id == id }?.title ?? "예약 작업"
                        }
                        let rowKey = MorphCodeMessageRowKey(
                            message: msg,
                            previousCreatedAt: previous?.createdAt,
                            isLatestReply: msg.id == latestReplyId,
                            isEditing: isEditing,
                            editingText: isEditing ? editingText : "",
                            editRestoresFiles: isEditing ? editRestoresFiles : false,
                            isCopied: copiedMessageId == msg.id,
                            isFindMatch: isMatch,
                            isActiveFindMatch: isActiveMatch,
                            canEdit: canEdit,
                            isPlanMode: isPlanMode,
                            hasPendingPlanApproval: hasPendingPlan,
                            isCompactWidth: isCompactWidth,
                            expandedApprovalDetailIds: expandedApprovalDetailIds,
                            feedbackApprovalId: feedbackApprovalId,
                            approvalFeedback: feedbackApprovalId == nil ? "" : approvalFeedback,
                            approvalStates: approvalStates,
                            revertTargets: revertTargets,
                            scheduleTitle: scheduleTitle
                        )
                        VStack(alignment: .leading, spacing: 22) {
                            if let change = modelSwitches[msg.id] {
                                CodeModelSwitchDividerView(change: change)
                            }
                            MorphCodeMessageRowView(key: rowKey) {
                                messageRow(msg, previous: previous, isLatestReply: msg.id == latestReplyId)
                                    .background(findHighlight(isMatch: isMatch, isActive: isActiveMatch))
                            }
                            .equatable()
                        }
                        .padding(.top, index == 0 ? 0 : 22)
                        .id(msg.id)
                    }
                }
                .equatable()

                // Keep the live-turn container mounted (with zero spacing when idle) so
                // `.transition(.morphSubmitRise)` animates cleanly when `activeRun?.launchId` appears.
                VStack(alignment: .leading, spacing: 22) {
                    if let run = activeRun {
                        if let prompt = run.pendingPrompt {
                            if let model = run.pendingModel, let effort = run.pendingEffort,
                               let change = CodeModelSwitch.pending(after: shown, model: model, effort: effort, options: modelOptions) {
                                CodeModelSwitchDividerView(change: change)
                                    .transition(.opacity)
                            }
                            CodeHoverActions {
                                userPromptCard(prompt, attachedImages: run.pendingImages)
                            } actions: {
                                lucideActionButton(.copy, label: "복사") {
                                    copyText(prompt)
                                }
                            }
                            .transition(.morphSubmitRise(distance: reduceMotion ? 0 : 16))
                            .id("pending-\(run.launchId)")
                        }
                        CodeLiveTurnView(
                            run: run
                        ) {
                            Task { await state.cancelCodeTurn(threadId: run.threadId) }
                        } onSubmitSecret: { block, value in
                            await submitSecretRequest(block: block, value: value, threadId: run.threadId)
                        } onDeclineSecret: { block in
                            await declineSecretRequest(block: block, threadId: run.threadId)
                        } macSyncLabelForSecret: { block in
                            macSyncLabel(for: block, threadId: run.threadId)
                        } onSyncSecretFromMac: { block in
                            await syncSecretRequestFromMac(block: block, threadId: run.threadId)
                        } userInput: { block in
                            userPromptCard(block.content ?? "", imageBlocks: block.images ?? [])
                        } approvalCard: { approval in
                            liveApprovalCard(approval)
                        } questionCard: { question in
                            CodeQuestionCard(question: question) { action, answers in
                                await state.answerCodeQuestion(
                                    id: question.id,
                                    action: action,
                                    answers: answers,
                                    threadId: run.threadId
                                )
                            }
                        }
                        .transition(.morphSubmitRise(distance: reduceMotion ? 0 : 12))
                        .id("live-\(run.launchId)")
                    } else if let thread = activeThread {
                        if let question = state.pendingCodeQuestionsByThread[thread.id]?.first {
                            CodeQuestionCard(question: question) { action, answers in
                                await state.answerCodeQuestion(
                                    id: question.id,
                                    action: action,
                                    answers: answers,
                                    threadId: thread.id
                                )
                            }
                        }
                    }
                }
                .padding(.top, shown.isEmpty || !hasLiveTail ? 0 : 22)
                .animation(reduceMotion ? AnymorphMotion.fast : AnymorphMotion.submit, value: activeRun?.launchId)
            }
            .frame(maxWidth: Self.columnWidth, alignment: .leading)
            .padding(.horizontal, Self.horizontalPadding)
            .padding(.top, (hasTopBanner ? 60 : 18) + topInset)
            .padding(.bottom, 22)
            .frame(maxWidth: .infinity)
        }
        .id(threadId ?? "")
        .withoutAnimationOnThreadSwitch(threadId)
        .morphDialog(item: $revertCandidate) { reply in
            MorphDialogContent(
                title: "이 작업의 파일 변경을 되돌릴까요?",
                message: "이 작업이 바꾼 파일을 작업 전으로 돌립니다. 그 뒤에 다시 바뀐 파일은 그대로 둡니다.",
                confirmTitle: "파일 \(reply.fileChanges?.count ?? 0)개 되돌리기",
                isDestructive: true
            ) { _ in
                await state.revertCodeTurn(threadId: reply.threadId, messageId: reply.id)
            }
        }
        .overlay {
            Group {
                switch presentation {
                case .emptySyncing(let source):
                    threadEmptySyncState(source)
                        .transition(.opacity)
                case .emptyError(let source, let message):
                    if let thread = activeThread {
                        threadEmptyErrorState(source: source, message: message, thread: thread)
                            .transition(.opacity)
                    }
                case .none, .inlineSyncing:
                    EmptyView()
                }
            }
            .animation(AnymorphMotion.fast, value: presentation)
            .withoutAnimationOnThreadSwitch(threadId)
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
            Button("다시 시도") {
                Task { await state.hydrateAndLoadCodeMessages(threadId: thread.id) }
            }
            .morphPill(.secondary)
            .padding(.top, 2)
        }
        .padding(.horizontal, 24)
        .padding(.top, topInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Reveals hidden in-memory messages first, then fetches the next older server page, anchoring scroll to the prior top row.
    private func olderMessagesButton(
        threadId: String,
        firstMessageId: String?,
        hiddenLocalCount: Int,
        revealLocalOlder: @escaping (String?) -> Void,
        expandForServerLoad: @escaping () -> Void
    ) -> some View {
        HStack {
            Spacer()
            if state.isLoadingOlderCodeMessages {
                ProgressView().controlSize(.small)
            } else {
                Button("이전 메시지 더 보기") {
                    if hiddenLocalCount > 0 {
                        revealLocalOlder(firstMessageId)
                    } else {
                        expandForServerLoad()
                        Task {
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
    private func liveApprovalCard(_ apr: CodeApproval) -> some View {
        if apr.actionKind == "plan_approval" {
            planApprovalCard(apr)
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
            toolApprovalCard(block, approval: apr)
        }
    }

    /// Whether the thread has a plan from Plan mode waiting for approval, which then owns the plan's actions.
    private func hasPendingPlanApproval(threadId: String) -> Bool {
        if state.codeLiveRuns[threadId]?.approval?.actionKind == "plan_approval" {
            return true
        }
        return state.codeApprovals.contains {
            $0.threadId == threadId && $0.actionKind == "plan_approval" && $0.status == "pending"
        }
    }

    /// A plan waiting for approval: its Markdown, then implementing it in the chosen way or asking for changes.
    private func planApprovalCard(_ apr: CodeApproval) -> some View {
        CodePlanApprovalCard(approval: apr, imageLoader: activeFileLoader) { decision in
            Task {
                switch decision {
                case .implement(let accessMode, let clearContext):
                    submitScrollTrigger += 1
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

    /// Active pending tool approval for keyboard Y/N approval shortcuts on macOS.
    private func activePendingApproval(for threadId: String) -> CodeApproval? {
        if let liveApr = activeRun?.approval, liveApr.status == "pending", liveApr.actionKind != "plan_approval" {
            return liveApr
        }
        return state.codeApprovalsByThread[threadId]?.first(where: { $0.status == "pending" && $0.actionKind != "plan_approval" })
    }

    /// Codex-style empty state hero; shares the persistent composer dock on the outer container so
    /// submitting the first prompt never remounts or flashes the composer.
    private var emptyState: some View {
        #if os(iOS)
        GeometryReader { proxy in
            ScrollView {
                emptyStateContent
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        dismissComposerKeyboard()
                    }
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.immediately)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #else
        emptyStateContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        #endif
    }

    private var emptyStateContent: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            VStack(spacing: 18) {
                MorphAssistantMark(width: 52)
                Text("What shall we build?")
                    .anymorphText(.title, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    .multilineTextAlignment(.center)
                if boundThreadId == nil,
                   state.codeNewThread == nil,
                   state.codeThreads.isEmpty,
                   state.isSyncingRemoteCodeWorkspace {
                    HStack(spacing: 6) {
                        MorphSyncIcon(size: 11.5, color: AnymorphColor.fgSecondary)
                        MorphShimmerText("원격 스레드 동기화 중…", scale: .footnote, weight: .emphasis)
                    }
                    .transition(.opacity)
                }
            }
            .animation(AnymorphMotion.fast, value: state.isSyncingRemoteCodeWorkspace)
            .padding(.top, topInset)
            .padding(.horizontal, 24)
            Spacer(minLength: 24)
        }
    }

    #if os(iOS)
    private func dismissComposerKeyboard() {
        composerFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
    #endif

    // MARK: - Turn Rows

    @ViewBuilder
    private func messageRow(_ msg: CodeMessage, previous: CodeMessage?, isLatestReply: Bool) -> some View {
        switch msg.role {
        case "user":
            if editingMessageId == msg.id {
                promptEditor(msg)
            } else {
                userMessageRow(msg)
            }
        case "system":
            if msg.isCompactionMarker {
                CodeCompactionDividerView(meta: msg.compaction)
            } else {
                systemNoteRow(msg)
            }
        default:
            assistantTurn(msg, previous: previous, isLatest: isLatestReply)
        }
    }

    /// A stored request with Codex's quiet icons under it: copy, and edit while no turn runs. A phone reaches
    /// them by holding the request.
    private func userMessageRow(_ msg: CodeMessage) -> some View {
        let userImages = (msg.blocks ?? []).filter { $0.kind == "image" || $0.artifactKind == "image" }
        // A scheduled task posts its prompt as the member would; the line above it names the task.
        let scheduledBy = msg.scheduleId.map { id in state.codeSchedules.first { $0.id == id }?.title ?? "예약 작업" }
        let canEdit = activeRun == nil
        return CodeHoverActions {
            userPromptCard(msg.content, imageBlocks: userImages, scheduledBy: scheduledBy)
        } actions: {
            copyButton(msg)
            if canEdit {
                lucideActionButton(.pencil, label: "수정") {
                    startEditing(msg)
                }
            }
        }
        .contextMenu {
            Button("복사") { copyText(msg.content) }
            if canEdit {
                Button("수정") { startEditing(msg) }
            }
        }
    }

    private func startEditing(_ msg: CodeMessage) {
        editingText = msg.content
        editRestoresFiles = false
        editingMessageId = msg.id
    }

    /// A request opened for editing in place. Sending it again drops the conversation from here on and runs the
    /// edited request, after putting the files back when asked.
    private func promptEditor(_ msg: CodeMessage) -> some View {
        let changedFiles = filesChanged(from: msg)
        let edited = editingText.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .trailing, spacing: 10) {
            TextField("요청", text: $editingText, axis: .vertical)
                .textFieldStyle(.plain)
                .font(AnymorphFonts.font(.reading, weight: .base))
                .foregroundStyle(AnymorphColor.fgPrimary)
                .lineLimit(1...12)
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
                        Toggle("파일도 되돌리기", isOn: $editRestoresFiles)
                            .toggleStyle(AnymorphSwitchStyle())
                        Text("파일 \(changedFiles)개도 이 요청 전으로 되돌리기")
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Button("취소") { editingMessageId = nil }
                        .anymorphButton(size: .md, appearance: .ghost)
                    Button("다시 보내기") {
                        let restore = editRestoresFiles && changedFiles > 0
                        editingMessageId = nil
                        Task { await state.editCodeMessage(threadId: msg.threadId, messageId: msg.id, prompt: edited, restoreFiles: restore) }
                    }
                    .anymorphButton(size: .md, appearance: .solid)
                    .disabled(edited.isEmpty || activeRun != nil)
                }
                VStack(alignment: .trailing, spacing: 8) {
                    if changedFiles > 0 {
                        HStack(spacing: 8) {
                            Toggle("파일도 되돌리기", isOn: $editRestoresFiles)
                                .toggleStyle(AnymorphSwitchStyle())
                                .labelsHidden()
                            Text("파일 \(changedFiles)개도 이 요청 전으로 되돌리기")
                                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                            Spacer(minLength: 0)
                        }
                    }
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        Button("취소") { editingMessageId = nil }
                            .anymorphButton(size: .md, appearance: .ghost)
                        Button("다시 보내기") {
                            let restore = editRestoresFiles && changedFiles > 0
                            editingMessageId = nil
                            Task { await state.editCodeMessage(threadId: msg.threadId, messageId: msg.id, prompt: edited, restoreFiles: restore) }
                        }
                        .anymorphButton(size: .md, appearance: .solid)
                        .disabled(edited.isEmpty || activeRun != nil)
                    }
                }
            }
            Text("이 요청 뒤의 대화는 지우고 고친 요청부터 다시 실행합니다.")
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
        }
        .frame(maxWidth: 660, alignment: .trailing)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, isCompactWidth ? 16 : 60)
    }

    /// How many files the turns after a request changed, which editing it can put back.
    private func filesChanged(from request: CodeMessage) -> Int {
        guard let start = messages.firstIndex(where: { $0.id == request.id }) else { return 0 }
        let paths = messages[start...].filter { $0.role == "assistant" }.flatMap { $0.fileChanges ?? [] }.map(\.path)
        return Set(paths).count
    }

    /// A revert's note: a quiet line in the conversation, with the way back while the revert stands.
    private func systemNoteRow(_ note: CodeMessage) -> some View {
        HStack(spacing: 8) {
            MorphLucideIcon(.undo, size: 12.5)
                .foregroundStyle(AnymorphColor.fgTertiary)
                .frame(width: 14)
            Text(note.content)
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                .fixedSize(horizontal: false, vertical: true)
            if activeRun == nil, revertStands(note) {
                Button {
                    Task { await state.revertCodeTurn(threadId: note.threadId, messageId: note.id) }
                } label: {
                    HStack(spacing: 4) {
                        MorphLucideIcon(.redo, size: 11.5)
                        Text("다시 적용")
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary)
                    }
                    .foregroundStyle(AnymorphColor.fgQuaternary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
            }
            Spacer(minLength: 0)
        }
    }

    /// Whether a note records a revert that still stands: it put back a reply's files and was not undone since.
    private func revertStands(_ note: CodeMessage) -> Bool {
        guard note.checkpointId != nil, let target = note.revertOf,
              messages.first(where: { $0.id == target })?.role != "system" else { return false }
        return !messages.contains { $0.revertOf == note.id }
    }

    /// Whether a reply's file changes are in place: no revert of them stands.
    private func changesInPlace(_ reply: CodeMessage) -> Bool {
        !messages.contains { $0.revertOf == reply.id && revertStands($0) }
    }

    /// The member's prompt: a subtle rounded surface on the right, as in Codex. A scheduled run's prompt carries its
    /// task's name above it.
    private func userPromptCard(
        _ text: String,
        attachedImages: [CodeImageAttachment] = [],
        imageBlocks: [CodeTurnBlock] = [],
        scheduledBy: String? = nil
    ) -> some View {
        VStack(alignment: .trailing, spacing: 8) {
            if let scheduledBy {
                HStack(spacing: 5) {
                    Image(systemName: "clock")
                        .font(.system(size: 10, weight: .regular))
                    Text("예약 실행 · \(scheduledBy)")
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(1)
                }
                .foregroundStyle(AnymorphColor.fgTertiary)
            }
            if !attachedImages.isEmpty {
                MorphFlowLayout(spacing: 8, lineSpacing: 8, alignment: .trailing) {
                    ForEach(attachedImages) { img in
                        if let b64 = img.dataBase64, let data = Data(base64Encoded: b64) {
                            MorphInlineImageView(
                                source: img.name,
                                alt: "",
                                maxHeight: 140,
                                maxWidth: 200,
                                preloadedData: data,
                                onTap: { title, d in lightboxImage = MorphLightboxImageItem(title: title, data: d) }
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
                                loader: activeFileLoader,
                                onTap: { title, d in lightboxImage = MorphLightboxImageItem(title: title, data: d) }
                            )
                        }
                    }
                }
            }
            // A picture sent on its own has no words to put in a bubble.
            if !text.isEmpty {
                CodeRequestBubble(text: text)
            }
        }
        .frame(maxWidth: 660, alignment: .trailing)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 60)
    }

    /// A finished turn in Codex's order: the messages the member sent while it ran, the folded work log, the
    /// Markdown answer with its inline images, cards for images, documents, browser live views and approvals
    /// still waiting, then Codex's quiet row of actions, in view under the latest answer and under the others while
    /// the pointer is over them.
    private func assistantTurn(_ msg: CodeMessage, previous: CodeMessage?, isLatest: Bool) -> some View {
        let blocks = msg.blocks ?? []
        // Messages sent into the turn stay in the conversation, so folding the work log never hides them.
        let sentWhileRunning = blocks.filter { block in
            block.kind == "user_input" && block.isUserInputShown
        }
        let compactions = blocks.filter { block in
            block.kind == "compaction" && !block.isRunning
        }
        let workItems = CodeTurnSummary.workItems(blocks.filter { $0.kind != "user_input" && $0.kind != "compaction" }, answer: msg.content)
        let cardBlocks = blocks.filter { blk in
            if blk.kind == "local_approval" {
                // Decided approvals are part of the work log.
                return blk.status == "pending"
            }
            guard blk.kind == "artifact"
                || blk.kind == "image"
                || blk.kind == "browser_live_view"
                || blk.kind == "html_preview"
                || blk.kind == "secret_request" else {
                return false
            }
            // Avoid rendering the same workspace image twice if Markdown already embeds it via ![...](path).
            let isImage = blk.kind == "image"
                || blk.artifactKind == "image"
                || (blk.mimeType?.lowercased().hasPrefix("image/") ?? false)
            if isImage, let path = blk.filePath, !path.isEmpty {
                let base = URL(fileURLWithPath: path).lastPathComponent
                if msg.content.contains("](\(path)") || msg.content.contains("](\(base)") || msg.content.contains("(\(path))") || msg.content.contains("(\(base))") {
                    return false
                }
            }
            return true
        }

        let turn = VStack(alignment: .leading, spacing: 12) {
            ForEach(sentWhileRunning) { block in
                userPromptCard(block.content ?? "", imageBlocks: block.images ?? [])
            }

            ForEach(compactions) { block in
                CodeCompactionDividerView(meta: block.compaction)
            }

            let elapsedSeconds = turnSeconds(msg, previous: previous)
            let isStoppedOrFailed = msg.content == "작업을 중지했습니다." || msg.content.hasPrefix("작업이 실패했습니다.")
            let hasActionWork = workItems.contains {
                if case .thinking = $0 { return false }
                return true
            }
            let showsWorkedRow = hasActionWork || (!isStoppedOrFailed && (elapsedSeconds ?? 0) > 0)
            let hasAnswerText = !msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if showsWorkedRow {
                CodeWorkedRow(seconds: elapsedSeconds, items: workItems)
                if hasAnswerText {
                    Rectangle()
                        .fill(AnymorphColor.strokeLight)
                        .frame(height: 1)
                }
            }

            if hasAnswerText {
                answerText(msg.content)
            }

            if isLatest,
               activeRun == nil,
               let thread = activeThread,
               thread.accessMode == .plan || msg.accessMode == .plan,
               !msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               msg.content != "작업을 중지했습니다.",
               !msg.content.hasPrefix("작업이 실패했습니다."),
               !hasPendingPlanApproval(threadId: thread.id) {
                planReviewBar(msg, thread: thread)
            }

            if !cardBlocks.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(cardBlocks) { block in
                        switch block.kind {
                        case "artifact", "image":
                            artifactRow(block)
                        case "browser_live_view":
                            browserLiveViewCard(block)
                        case "local_approval":
                            localApprovalCard(block)
                        case "html_preview":
                            CodeHTMLPreviewBlockView(block: block)
                        case "secret_request":
                            CodeSecretRequestCard(
                                block: block,
                                macSyncLabel: macSyncLabel(for: block, threadId: msg.threadId),
                                onSyncFromMac: {
                                    await syncSecretRequestFromMac(block: block, threadId: msg.threadId)
                                },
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
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        return CodeHoverActions(alignment: .leading, alwaysVisible: isLatest, showsOnTouch: true) {
            turn
        } actions: {
            turnActions(msg)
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

    private func macSyncLabel(for block: CodeTurnBlock, threadId: String) -> String? {
        #if os(macOS)
        guard !state.isLocalCodeThread(threadId) else { return nil }
        guard let item = block.questions?.first else { return nil }
        if let preset = item.cliPreset?.trimmingCharacters(in: .whitespacesAndNewlines), !preset.isEmpty {
            return "Mac \(preset) 인증 동기화"
        }
        if let key = item.envKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            return "Mac에서 \(key) 가져오기"
        }
        return nil
        #else
        return nil
        #endif
    }

    private func syncSecretRequestFromMac(block: CodeTurnBlock, threadId: String) async -> String? {
        return nil
    }

    /// How long a turn ran: from the request to the stored reply.
    private func turnSeconds(_ reply: CodeMessage, previous: CodeMessage?) -> Int? {
        guard let previous, previous.role == "user",
              let start = MorphPalette.parseDate(previous.createdAt),
              let end = MorphPalette.parseDate(reply.createdAt) else { return nil }
        return Int(end.timeIntervalSince(start))
    }

    private func answerText(_ markdown: String) -> some View {
        MorphMarkdownText(
            markdown,
            scale: .reading,
            preserveLineBreaks: false,
            imageLoader: activeFileLoader,
            onTapImage: { title, data in
                lightboxImage = MorphLightboxImageItem(title: title, data: data)
            }
        )
        .equatable()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func artifactRow(_ block: CodeTurnBlock) -> some View {
        let isImage = block.kind == "image"
            || block.artifactKind == "image"
            || (block.mimeType?.lowercased().hasPrefix("image/") ?? false)
        let imageSource = block.imageUrl
            ?? block.artifactId.map { "/v1/code/artifacts/\($0)/content" }
            ?? block.filePath

        if isImage, let src = imageSource, !src.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "photo")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                    Text(block.title ?? block.filePath ?? "생성된 이미지")
                        .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                        .lineLimit(1)
                    Spacer()
                    if showsImagePath, let path = block.filePath {
                        Text(path)
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                            .lineLimit(1)
                    }
                }
                MorphInlineImageView(
                    source: src,
                    alt: "",
                    maxHeight: 380,
                    loader: activeFileLoader,
                    onTap: { title, data in
                        lightboxImage = MorphLightboxImageItem(title: block.title ?? title, data: data)
                    }
                )
            }
            .padding(12)
            .background(flatCardChrome)
        } else {
            Button {
                let localURL: URL? = block.filePath.flatMap { path in
                    guard let pid = activeProject?.id else { return nil }
                    return state.resolveLocalCodeFileURL(
                        source: path,
                        projectId: pid,
                        threadId: activeThread?.id,
                        isLocal: state.isLocalCodeProject(pid)
                    )
                }
                openedFile = MorphFileItem(
                    id: block.id,
                    name: block.title ?? block.filePath.map { ($0 as NSString).lastPathComponent } ?? "문서",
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
                        Text(block.title ?? "문서 산출물")
                            .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                            .lineLimit(1)
                        Text(block.filePath ?? block.mimeType ?? "미리보기 열기")
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text("미리보기")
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

    private func browserLiveViewCard(_ block: CodeTurnBlock) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                MorphServiceIcon("safari")
                VStack(alignment: .leading, spacing: 1) {
                    Text(block.title ?? "Browser Session")
                        .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                    if let profile = block.browserProfile {
                        Text("Profile \(profile)")
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                    }
                }
                Spacer()
                if let fallbackURL = block.liveViewUrl.flatMap(URL.init(string:)) {
                    Button("Open Live View") {
                        openURL(fallbackURL)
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
    private func localApprovalCard(_ block: CodeTurnBlock, approval: CodeApproval? = nil) -> some View {
        let apr = approval ?? block.approvalId.flatMap { id in state.codeApprovals.first { $0.id == id } }
        if (apr?.actionKind ?? block.actionKind) == "plan_approval", let plan = apr ?? planApproval(from: block) {
            planApprovalCard(plan)
        } else {
            toolApprovalCard(block, approval: apr)
        }
    }

    /// A plan approval rebuilt from its block when the approval list has not loaded it yet.
    private func planApproval(from block: CodeTurnBlock) -> CodeApproval? {
        guard let approvalId = block.approvalId else { return nil }
        let thread = activeThread
        return CodeApproval(
            id: approvalId,
            threadId: thread?.id ?? "",
            projectId: thread?.projectId ?? "",
            memberId: thread?.memberId ?? "",
            target: thread?.executionTarget ?? .local,
            actionKind: "plan_approval",
            title: block.title ?? "구현 계획",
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
    private func toolApprovalCard(_ block: CodeTurnBlock, approval: CodeApproval? = nil) -> some View {
        let apr = approval ?? block.approvalId.flatMap { id in state.codeApprovals.first { $0.id == id } }
        let status = apr?.status ?? block.status ?? "pending"
        let isPending = status == "pending"
        let allowThread = apr?.allowThreadAllowed ?? block.allowThreadAllowed ?? false
        let prefix = apr?.commandPrefix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let allowsPrefix = allowThread && apr?.allowPrefixAllowed == true && !prefix.isEmpty
        let command = apr?.commandPreview?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let diff = apr?.diffPreview?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let summary = apr?.summary.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fallback = summary.isEmpty ? (apr?.payload ?? block.content ?? "") : summary
        let threadId = apr?.threadId ?? activeThread?.id
        let cardKey = block.approvalId ?? block.id
        let hasTechnicalDetails = !command.isEmpty || !diff.isEmpty
        let detailsExpanded = expandedApprovalDetailIds.contains(cardKey)
        let intentSummary: String = {
            if !summary.isEmpty { return summary }
            if !command.isEmpty {
                let firstLine = command.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? command
                return "터미널 명령을 실행합니다: \(firstLine.prefix(80))"
            }
            if !diff.isEmpty {
                return "워크스페이스 파일 변경을 적용합니다."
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
                Text(block.title ?? "실행 승인 요청")
                    .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                Spacer()
                #if os(macOS)
                if isPending {
                    Text("Y 허용 · N 거절")
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, monospaced: true)
                }
                #endif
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
                Button {
                    withAnimation(AnymorphMotion.base) {
                        if detailsExpanded {
                            expandedApprovalDetailIds.remove(cardKey)
                        } else {
                            expandedApprovalDetailIds.insert(cardKey)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text("세부 내용 보기")
                            .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                        CodeDisclosureChevron(expanded: detailsExpanded)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)

                if detailsExpanded {
                    VStack(alignment: .leading, spacing: 8) {
                        if !command.isEmpty {
                            approvalPreview(command, language: "shell", maxHeight: 160)
                        }
                        if !diff.isEmpty {
                            approvalPreview(diff, language: "diff", maxHeight: 260)
                        }
                    }
                }
            }

            if isPending, let aprId = block.approvalId {
                if feedbackApprovalId == aprId {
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
        .padding(12)
        .background(flatCardChrome)
        .animation(AnymorphMotion.fast, value: feedbackApprovalId)
    }

    @ViewBuilder
    private func approvalButtons(aprId: String, threadId: String?, allowThread: Bool, prefix: String?) -> some View {
        Button {
            MorphHaptics.success()
            Task { await state.decideCodeApproval(id: aprId, decision: "allow_once", threadId: threadId) }
        } label: {
            Text("한 번 허용")
                .frame(maxWidth: .infinity)
        }
        .anymorphButton(size: .md, appearance: .solid)

        if allowThread {
            Button {
                MorphHaptics.success()
                Task { await state.decideCodeApproval(id: aprId, decision: "allow_thread", threadId: threadId) }
            } label: {
                Text("이번 스레드 허용")
                    .frame(maxWidth: .infinity)
            }
            .anymorphButton(size: .md, appearance: .secondary)
        }

        if let prefix {
            Button {
                MorphHaptics.success()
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
                Text("항상 허용: \(prefix)")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 220)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(maxWidth: .infinity)
            }
            .anymorphButton(size: .md, appearance: .secondary)
            .help("이 프로젝트에서 \(prefix)로 시작하는 명령은 묻지 않고 실행합니다")
        }

        Button {
            approvalFeedback = ""
            feedbackApprovalId = aprId
        } label: {
            Text("거절")
                .frame(maxWidth: .infinity)
        }
        .anymorphButton(size: .md, appearance: .secondary)
    }

    /// The optional reason field that 거절 opens in place of the buttons, with 거절 and 취소 under it.
    private func rejectionField(aprId: String, threadId: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("거절 이유나 다른 방법 (선택)", text: $approvalFeedback, axis: .vertical)
                .textFieldStyle(.plain)
                .font(AnymorphFonts.font(.callout, weight: .base))
                .foregroundStyle(AnymorphColor.fgPrimary)
                .lineLimit(1...4)
                .focused($isRejectionFieldFocused)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                        .fill(AnymorphColor.bgSubtle)
                )
                .onSubmit { sendRejection(aprId: aprId, threadId: threadId) }
                .onAppear { isRejectionFieldFocused = true }
            HStack(spacing: 8) {
                Button {
                    sendRejection(aprId: aprId, threadId: threadId)
                } label: {
                    Text("거절")
                        .frame(maxWidth: .infinity)
                }
                .anymorphButton(size: .md, appearance: .solid)
                Button {
                    feedbackApprovalId = nil
                    approvalFeedback = ""
                } label: {
                    Text("취소")
                        .frame(maxWidth: .infinity)
                }
                .anymorphButton(size: .md, appearance: .secondary)
            }
        }
    }

    /// Rejects with the reason in the field, or with none when the member left it empty.
    private func sendRejection(aprId: String, threadId: String?) {
        let reason = approvalFeedback.trimmingCharacters(in: .whitespacesAndNewlines)
        MorphHaptics.light()
        feedbackApprovalId = nil
        approvalFeedback = ""
        Task {
            await state.decideCodeApprovalWithFeedback(id: aprId, decision: "denied", reason: reason, threadId: threadId)
        }
    }

    /// A command or diff an approval would run or apply, with syntax colors and diff line tints.
    private func approvalPreview(_ text: String, language: String, maxHeight: CGFloat) -> some View {
        let lines = Array(MorphSyntaxHighlighter.tokenize(text, language: language).prefix(400))
        let isDiff = language == "diff"
        // A command wraps at the card's width so all of it shows, and a diff keeps its columns and scrolls sideways.
        let axes: Axis.Set = isDiff ? [.vertical, .horizontal] : .vertical
        return ScrollView(axes, showsIndicators: true) {
            MorphCodeLines(lines: lines, showsLineNumbers: false, wraps: !isDiff, tintsDiffLines: isDiff)
                .padding(.vertical, 8)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, maxHeight: maxHeight, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                .fill(AnymorphColor.bgSubtle)
        )
        .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
    }

    /// Plan mode's answer, reviewed: one click implements it under default permissions, Full access or a fresh
    /// context, as Claude Code offers after a plan. Request changes keeps Plan mode and returns to the composer.
    private func planReviewBar(_ msg: CodeMessage, thread: CodeThread) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                CodeApprovalIcon(actionKind: "plan_approval", size: 13, weight: .semibold, color: AnymorphColor.fgPrimary)
                Text("Review plan · Ready to implement")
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
        Button("Implement (Ask first)") {
            implementPlan(msg, thread: thread, accessMode: .defaultPermissions, clearContext: false)
        }
        .anymorphButton(size: .md, appearance: .solid)
        .help("Implement with default permissions, asking before risky actions")
        Button {
            implementPlan(msg, thread: thread, accessMode: .fullAccess, clearContext: false)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "bolt")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(AnymorphColor.accessFull)
                Text("Full access")
            }
        }
        .anymorphButton(size: .md, appearance: .secondary)
        .help("Implement with full workspace access without prompting")
        Button("Fresh context") {
            implementPlan(msg, thread: thread, accessMode: .defaultPermissions, clearContext: true)
        }
        .anymorphButton(size: .md, appearance: .secondary)
        .help("Compact conversation and implement this plan in a fresh context")
    }

    private var planRevisionButton: some View {
        Button("Request changes") {
            accessModeBinding.wrappedValue = .plan
            composerFocused = true
        }
        .anymorphButton(size: .md, appearance: .ghost)
        .help("Stay in Plan mode and focus the composer to request plan changes")
    }

    private func implementPlan(_ msg: CodeMessage, thread: CodeThread, accessMode: CodeAccessMode, clearContext: Bool) {
        submitScrollTrigger += 1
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

    /// Unified action row under an answer: Lucide copy, fork, revert when files changed, and quiet timestamp.
    @ViewBuilder
    private func turnActions(_ msg: CodeMessage) -> some View {
        if !msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            copyButton(msg)
        }
        if activeRun == nil {
            lucideActionButton(.gitBranch, label: "여기서 대화 분기") {
                Task { await state.forkCodeThread(threadId: msg.threadId, messageId: msg.id) }
            }
        }
        if let changes = msg.fileChanges, !changes.isEmpty {
            if msg.checkpointId != nil, activeRun == nil, changesInPlace(msg) {
                lucideActionButton(.undo, label: "파일 되돌리기") {
                    revertCandidate = msg
                }
            }
            Text(fileChangeSummary(changes))
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, tabular: true)
                .lineLimit(1)
                .padding(.horizontal, 4)
        }
        #if os(macOS)
        Text(MorphPalette.timeLabel(msg.createdAt))
            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, tabular: true)
            .padding(.horizontal, 4)
        #endif
    }

    /// Lucide copy icon, which turns into a check for a moment after copying.
    private func copyButton(_ msg: CodeMessage) -> some View {
        let copied = copiedMessageId == msg.id
        return lucideActionButton(copied ? .check : .copy, label: copied ? "복사됨" : "복사") {
            copyMessage(msg)
        }
    }

    /// "파일 2개 변경 +12 −3", as Codex sums up a turn's edits.
    private func fileChangeSummary(_ changes: [CodeGitFileChange]) -> String {
        let added = changes.reduce(0) { $0 + $1.additions }
        let removed = changes.reduce(0) { $0 + $1.deletions }
        return "파일 \(changes.count)개 변경 +\(added) −\(removed)"
    }

    private func copyMessage(_ msg: CodeMessage) {
        copyText(msg.content)
        copiedMessageId = msg.id
        Task {
            try? await Task.sleep(for: .seconds(1.4))
            if copiedMessageId == msg.id { copiedMessageId = nil }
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
        MorphHaptics.light()
        voiceDictator.stop()
        promptHistoryIndex = nil
        promptHistorySavedDraft = ""
        if let loopCmd = CodeLoopCommand.parse(composerText) {
            composerText = ""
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
        guard let boundThreadId else {
            guard let submission = state.beginCodePromptSubmit(mode: mode) else { return }
            submitScrollTrigger += 1
            Task { await state.finishCodePromptSubmit(submission) }
            return
        }
        let text = boundComposerText
        let attachments = boundAttachments
        guard boundProcessingImages == 0,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else { return }
        guard let submission = state.beginCodePromptForThread(
            threadId: boundThreadId,
            rawPrompt: text,
            attachments: attachments,
            model: boundModel,
            effort: boundEffort,
            accessMode: boundAccessMode,
            followUpMode: mode
        ) else { return }
        submitScrollTrigger += 1
        boundComposerText = ""
        boundAttachments = []
        Task {
            let sent = await state.finishCodePromptForThread(submission)
            // A request that did not go out comes back into an untouched composer.
            if !sent, boundComposerText.isEmpty, boundAttachments.isEmpty {
                boundComposerText = text
                boundAttachments = attachments
            }
        }
    }

    // MARK: - Composer Text, Attachments & Bound-Window Drafts

    /// The composer's text: the shared composer for the main window, the window's own for a bound one.
    private var composerText: String {
        get { boundThreadId == nil ? state.codeComposerText : boundComposerText }
        nonmutating set {
            if boundThreadId == nil {
                state.codeComposerText = newValue
            } else {
                boundComposerText = newValue
            }
        }
    }

    private var composerTextBinding: Binding<String> {
        boundThreadId == nil ? $state.codeComposerText : $boundComposerText
    }

    private var composerAttachments: [CodeImageAttachment] {
        boundThreadId == nil ? state.codeComposerAttachments : boundAttachments
    }

    private var composerProcessingImages: Int {
        boundThreadId == nil ? state.codeComposerProcessingImages : boundProcessingImages
    }

    /// The model, effort and permission mode the composer sends with: the main window's, or a bound window's own.
    private var modelBinding: Binding<String> {
        boundThreadId == nil ? $state.selectedCodeModel : $boundModel
    }

    private var effortBinding: Binding<CodeReasoningEffort> {
        boundThreadId == nil ? $state.selectedCodeEffort : $boundEffort
    }

    private var accessModeBinding: Binding<CodeAccessMode> {
        boundThreadId == nil ? $state.selectedCodeAccessMode : $boundAccessMode
    }

    /// Starts a bound window on its thread's model, effort and permission mode, or the composer's where the thread
    /// has none.
    private func loadBoundSettings() {
        boundModel = activeThread?.model ?? state.selectedCodeModel
        boundEffort = activeThread?.reasoningEffort ?? state.selectedCodeEffort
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
        let draft = CodeComposerDraft(text: boundComposerText, attachments: boundAttachments)
        guard state.codeDraftsByKey[key] != (draft.isEmpty ? nil : draft) else { return }
        if draft.isEmpty {
            state.codeDraftsByKey.removeValue(forKey: key)
        } else {
            state.codeDraftsByKey[key] = draft
        }
    }

    /// Reads the thread's saved draft into the bound window's composer.
    private func loadBoundDraft() {
        guard let key = boundDraftKey else { return }
        let draft = state.codeDraftsByKey[key] ?? CodeComposerDraft()
        if draft.text != boundComposerText {
            boundComposerText = draft.text
        }
        if draft.attachments != boundAttachments {
            boundAttachments = draft.attachments
        }
    }

    private func attachImages(_ picked: [MorphPickedImage]) {
        guard boundThreadId != nil else {
            state.attachCodeImages(picked)
            return
        }
        guard !picked.isEmpty else { return }
        boundProcessingImages += picked.count
        Task {
            var unreadable: [String] = []
            for item in picked {
                let result = await Task.detached(priority: .userInitiated) { MorphAppState.readCodeImage(item) }.value
                boundProcessingImages -= 1
                switch result {
                case .success(let attachment):
                    boundAttachments.append(attachment)
                case .failure(let failure):
                    unreadable.append(failure.name)
                }
            }
            if !unreadable.isEmpty {
                let names = unreadable.map { "‘\($0)’" }.joined(separator: ", ")
                state.showError("이미지를 첨부하지 못했습니다: \(names). PNG, JPEG, HEIC 같은 이미지 파일인지 확인해 주세요.")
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
        boundProcessingImages += documents.count
        Task {
            var failed: [String] = []
            for url in documents {
                let attachment = await Task.detached(priority: .userInitiated) { Self.readDocumentAttachment(url) }.value
                boundProcessingImages -= 1
                if let attachment {
                    boundAttachments.append(attachment)
                } else {
                    failed.append(url.lastPathComponent)
                }
            }
            if !failed.isEmpty {
                let names = failed.map { "‘\($0)’" }.joined(separator: ", ")
                state.showError("파일을 첨부하지 못했습니다: \(names) (15MB 이하 파일만 지원합니다).")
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
            boundAttachments.removeAll { $0.id == id }
        }
    }

    // MARK: - Prompt History (↑ / ↓)

    /// Steps through sent requests: -1 goes to an older one, +1 back toward the unsent draft. The field asks only
    /// with the caret on its first line (↑) or last line (↓), and only while no popover takes the arrows.
    private func navigatePromptHistory(_ delta: Int) -> Bool {
        let history = state.codePromptHistory
        if delta < 0 {
            guard !history.isEmpty else { return false }
            let next: Int
            if let index = promptHistoryIndex {
                next = index + 1
            } else {
                promptHistorySavedDraft = composerText
                next = 0
            }
            // At the oldest request ↑ stays put rather than moving the caret.
            guard next < history.count else { return promptHistoryIndex != nil }
            applyHistoryText(history[next], index: next)
            return true
        }
        guard let index = promptHistoryIndex else { return false }
        if index <= 0 || index - 1 >= history.count {
            applyHistoryText(promptHistorySavedDraft, index: nil)
            promptHistorySavedDraft = ""
        } else {
            applyHistoryText(history[index - 1], index: index - 1)
        }
        return true
    }

    private func applyHistoryText(_ text: String, index: Int?) {
        promptHistoryIndex = index
        guard text != composerText else { return }
        // The change below keeps the history position and opens no mention popover.
        isApplyingHistory = true
        isApplyingMention = true
        composerText = text
    }

    // MARK: - Voice Dictation

    private var isDictating: Bool {
        voiceDictator.isActive
    }

    private var composerDictation: MorphComposerDictation {
        #if DEBUG
        if let preview = MorphVoiceDictationQA.shared.overrideState {
            return preview
        }
        #endif
        let mappedPhase: MorphComposerDictation.Phase
        switch voiceDictator.phase {
        case .idle: mappedPhase = .idle
        case .connecting: mappedPhase = .connecting
        case .recording: mappedPhase = .recording
        case .finalizing: mappedPhase = .finalizing
        }
        return MorphComposerDictation(
            phase: mappedPhase,
            audioLevels: voiceDictator.audioLevels,
            elapsedSeconds: voiceDictator.elapsedSeconds,
            onStart: { startDictation() },
            onConfirm: {
                MorphHaptics.light()
                voiceDictator.confirm()
                composerFocused = true
            },
            onCancel: {
                MorphHaptics.light()
                voiceDictator.cancel()
                composerFocused = true
            }
        )
    }

    /// Starts Azure realtime dictation (`gpt-live-transcribe`) into the composer, appending after existing text.
    private func startDictation() {
        guard !isDictating else {
            voiceDictator.confirm()
            return
        }
        MorphHaptics.light()
        let base = composerText
        let contextKeywords = [
            activeProject?.name,
            activeThread?.branch,
            activeThread?.title,
        ].compactMap { value -> String? in
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        } + ["Morph Code"]
        let appState = state
        voiceDictator.start(
            baseText: base,
            keywords: contextKeywords,
            prompt: "",
            requestSession: { _ in
                try await appState.requestVoiceTranscriptionSession()
            },
            onText: { composed in
                composerText = composed
            }
        )
        composerFocused = true
    }

    private func composerDock() -> some View {
        let slashMatches = MorphCodeSlashCommand.matching(composerText, skills: state.codeSkills)
        let mentionMatches = activeMention.map {
            MorphComposerMentionItem.items(for: $0, files: state.codeFileSearchResults)
        } ?? []
        let hasSlash = !slashMatches.isEmpty
        let hasMention = !hasSlash && !mentionMatches.isEmpty

        return VStack(alignment: .leading, spacing: 8) {
            if let recovery = activeRecoveryBanner {
                poolRecoveryBanner(recovery)
            }

            if hasSlash {
                slashCommandPopover(commands: slashMatches)
            } else if hasMention, let mention = activeMention {
                fileMentionPopover(mention: mention, items: mentionMatches)
            }

            if let thread = activeThread, !state.activeCodeLoops(for: thread.id).isEmpty {
                activeLoopBanner(loops: state.activeCodeLoops(for: thread.id))
            }

            let alternate = state.codeFollowUpMode.alternate
            MorphCodexComposer(
                placeholder: composerPlaceholder,
                text: composerTextBinding,
                isBusy: activeRun != nil,
                hasAttachments: !composerAttachments.isEmpty,
                isSendBlocked: composerProcessingImages > 0,
                focused: $composerFocused,
                sendsWhileBusy: true,
                onStop: {
                    MorphHaptics.light()
                    guard let threadId = activeRun?.threadId else { return }
                    Task { await state.cancelCodeTurn(threadId: threadId) }
                },
                alternateSend: MorphComposerAlternateSend(title: alternate == .queue ? "Add to Queue" : "Steer Now") {
                    submitPrompt(mode: alternate)
                },
                onCycleMode: {
                    let mode = accessModeBinding
                    mode.wrappedValue = mode.wrappedValue.next
                    state.showInfo("권한 모드: \(mode.wrappedValue.label)")
                },
                onMoveSelection: { delta in
                    let count = hasSlash ? slashMatches.count : (hasMention ? mentionMatches.count : 0)
                    guard count > 0 else { return false }
                    popoverHighlightedIndex = (popoverHighlightedIndex + delta + count) % count
                    return true
                },
                onAcceptSelection: {
                    if hasSlash {
                        let idx = min(max(0, popoverHighlightedIndex), slashMatches.count - 1)
                        executeSlashCommand(slashMatches[idx])
                        return true
                    }
                    if hasMention {
                        let idx = min(max(0, popoverHighlightedIndex), mentionMatches.count - 1)
                        applyMention(mentionMatches[idx])
                        return true
                    }
                    return false
                },
                onDismissPopover: {
                    if isDictating {
                        voiceDictator.cancel()
                        return true
                    }
                    if hasSlash {
                        composerText = ""
                        popoverHighlightedIndex = 0
                        return true
                    }
                    if hasMention {
                        activeMention = nil
                        popoverHighlightedIndex = 0
                        return true
                    }
                    return false
                },
                attachmentTray: composerAttachmentTray,
                imageIntake: MorphComposerImageIntake(
                    attach: { attachPicked($0) },
                    onDropTargetChange: { isFieldDropTargeted = $0 }
                ),
                isDropTargeted: isWorkspaceDropTargeted || isFieldDropTargeted,
                dropLabel: "파일을 놓아 첨부하세요",
                showsShelf: activeThread == nil && activeRun == nil,
                queueTray: composerQueueTray,
                onHistory: { delta in
                    // The popovers own the arrows while they are open.
                    guard !hasSlash, !hasMention else { return false }
                    return navigatePromptHistory(delta)
                },
                dictation: composerDictation,
                onSubmit: { submitPrompt() }
            ) {
                codeShelf
            } leading: {
                toolsMenu
                MorphCodeAccessModeMenu(mode: accessModeBinding)
            } trailing: {
                MorphCodeModelMenu(state: state, model: modelBinding, effort: effortBinding)
                MorphCodeEffortMenu(state: state, model: modelBinding.wrappedValue, effort: effortBinding)
                    .padding(.leading, 2)
            }
        }
        .animation(AnymorphMotion.submit, value: activeThread?.queue?.map(\.id) ?? [])
        .withoutAnimationOnThreadSwitch(activeThread?.id)
        .frame(maxWidth: Self.columnWidth)
        .padding(.horizontal, Self.horizontalPadding)
        .padding(.top, 8)
        #if os(macOS)
        .padding(.bottom, 16)
        #else
        .padding(.bottom, MorphComposerDock.bottomPadding(
            focused: composerFocused,
            safeArea: bottomSafeArea,
            restingGap: composerRestingGap
        ))
        #endif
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
    /// move, edit, send now and delete.
    private var composerQueueTray: AnyView? {
        guard let thread = activeThread, let queue = thread.queue, !queue.isEmpty else { return nil }
        let threadId = thread.id
        return AnyView(MorphCodeQueueTray(
            queue: queue,
            editingItemId: editingQueueItemId,
            editingText: $editingQueueText,
            compact: isCompactWidth,
            actions: MorphCodeQueueActions(
                move: { itemId, delta in
                    Task { await state.moveCodeQueueItem(threadId: threadId, itemId: itemId, by: delta) }
                },
                beginEdit: { item in
                    editingQueueText = item.prompt
                    editingQueueItemId = item.id
                },
                saveEdit: { item in saveQueueEdit(item, threadId: threadId) },
                cancelEdit: { editingQueueItemId = nil },
                sendNow: { item in
                    MorphHaptics.light()
                    Task { await state.sendCodeQueueItemNow(threadId: threadId, itemId: item.id) }
                },
                delete: { item in
                    Task { await state.deleteCodeQueueItem(threadId: threadId, itemId: item.id) }
                }
            )
        ))
    }

    /// Lucide icon button for quiet message & queue actions.
    private func lucideActionButton(_ kind: MorphLucideKind, label: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            MorphLucideIcon(kind, size: 13.5)
        }
        .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
        .disabled(disabled)
        .help(label)
        .accessibilityLabel(label)
    }

    private func saveQueueEdit(_ item: CodeQueuedPrompt, threadId: String) {
        let text = editingQueueText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        editingQueueItemId = nil
        Task { await state.editCodeQueueItem(threadId: threadId, itemId: item.id, prompt: text) }
    }

    private var isCompactWidth: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact
        #else
        false
        #endif
    }

    /// The attachments waiting in the composer card; a click opens one, the remove button takes it out.
    private var composerAttachmentTray: AnyView? {
        let attachments = composerAttachments
        let processing = composerProcessingImages
        guard !attachments.isEmpty || processing > 0 else { return nil }
        return AnyView(
            MorphComposerAttachmentTray(
                attachments: attachments,
                processingCount: processing,
                onOpen: { attachment in
                    guard let base64 = attachment.dataBase64, let data = Data(base64Encoded: base64) else { return }
                    if attachment.isImage {
                        lightboxImage = MorphLightboxImageItem(title: attachment.name, data: data)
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
                },
                onRemove: { attachment in
                    removeAttachment(id: attachment.id)
                }
            )
        )
    }

    private struct RecoveryBannerModel {
        let message: String
        let fallback: CodeModelOption?
        let isError: Bool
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

    private func poolRecoveryBanner(_ banner: RecoveryBannerModel) -> some View {
        let actionButtons = HStack(spacing: 6) {
            if let fallback = banner.fallback {
                Button("Switch to \(CodeModelMenu.name(fallback))") {
                    modelBinding.wrappedValue = fallback.id
                    effortBinding.wrappedValue = effortBinding.wrappedValue.nearest(
                        in: CodeModelMenu.efforts(of: fallback.id, in: state.availableCodeModels)
                    )
                    state.codeTurnErrorBanner = nil
                }
                .morphPill(.primary)
            }
            Button("Providers") {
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

    private func slashCommandPopover(commands: [MorphCodeSlashCommand]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                #if os(macOS)
                Text("빠른 명령어 (↑↓ 선택 · Enter 실행)")
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                #else
                Text("빠른 명령어")
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                #endif
                Spacer()
                Button("닫기") {
                    composerText = ""
                    popoverHighlightedIndex = 0
                }
                .buttonStyle(.morphPlain)
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 2)

            ForEach(Array(commands.enumerated()), id: \.element.id) { idx, cmd in
                let isSelected = idx == min(popoverHighlightedIndex, max(0, commands.count - 1))
                Button {
                    executeSlashCommand(cmd)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: cmd.icon)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(AnymorphColor.fgSecondary)
                            .frame(width: 16)
                        Text(cmd.command)
                            .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary, monospaced: true)
                            .lineLimit(1)
                        Text(cmd.title)
                            .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                            .lineLimit(1)
                        Text(cmd.detail)
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                            .fill(isSelected ? AnymorphColor.bgSelected : .clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .onHover { inside in
                    if inside { popoverHighlightedIndex = idx }
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 6)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous)
                .fill(AnymorphColor.bgCard)
                .overlay(RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous).strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
                .shadow(color: AnymorphColor.composerShadow, radius: 10, y: 3)
        )
    }

    private func executeSlashCommand(_ cmd: MorphCodeSlashCommand) {
        composerText = ""
        popoverHighlightedIndex = 0
        switch cmd.action {
        case .accessMode(let mode):
            accessModeBinding.wrappedValue = mode
            state.showInfo("\(mode.label) 모드로 전환했습니다.")
        case .effort(let effort):
            // A level the model does not run at moves to its nearest level, as the Effort menu offers.
            let picked = effort.nearest(in: CodeModelMenu.efforts(of: modelBinding.wrappedValue, in: state.availableCodeModels))
            effortBinding.wrappedValue = picked
            state.showInfo("추론 강도: \(picked.label)")
        case .compact:
            if let threadId = activeThread?.id {
                Task { await state.compactCodeThread(threadId: threadId) }
            } else {
                state.showInfo("압축할 대화가 없습니다.")
            }
        case .loop:
            composerText = "/loop 5m "
        case .review:
            composerText = MorphCodeSlashCommand.reviewPrompt
        case .skill(let skill):
            composerText = MorphCodeSlashCommand.skillPrompt(skill)
        case .diff:
            state.codeInspectorSection = .changes
            state.isCodeInspectorPresented = true
        case .terminal:
            state.codeInspectorSection = .terminal
            state.isCodeInspectorPresented = true
        case .fork:
            if let tid = activeThread?.id {
                Task { await state.forkCodeThread(threadId: tid) }
            }
        case .clear, .newThread:
            state.startNewCodeThreadHere()
        }
        composerFocused = true
    }

    private func activeLoopBanner(loops: [CodeSchedule]) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "repeat")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(AnymorphColor.fgSecondary)
            if let first = loops.first {
                Text(loops.count == 1 ? "반복 루프 · \(first.title)" : "반복 루프 \(loops.count)개 활성 · \(first.title)")
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            Button("중지") {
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
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                .fill(AnymorphColor.bgGrouped)
                .overlay(
                    RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                        .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
                )
        )
    }

    private func fileMentionPopover(mention: MorphComposerMention, items: [MorphComposerMentionItem]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(mention.isFolderSearch ? "폴더 멘션 @\(mention.searchText)" : "멘션 @\(mention.query)")
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                Spacer()
                Button("닫기") {
                    activeMention = nil
                    popoverHighlightedIndex = 0
                }
                .buttonStyle(.morphPlain)
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 2)

            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                let isSelected = idx == min(popoverHighlightedIndex, max(0, items.count - 1))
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
                            .fill(isSelected ? AnymorphColor.bgSelected : .clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .onHover { inside in
                    if inside { popoverHighlightedIndex = idx }
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 6)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous)
                .fill(AnymorphColor.bgCard)
                .overlay(RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous).strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
                .shadow(color: AnymorphColor.composerShadow, radius: 10, y: 3)
        )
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

    /// The + menu's ways to attach images and files: the file panel and the clipboard on a Mac; the photo library,
    /// Files and the clipboard on iPhone and iPad. Pasting and dropping work without the menu.
    private var attachActions: [MorphComposerAttachAction] {
        #if os(macOS)
        [
            MorphComposerAttachAction(id: "file", title: "파일·이미지 첨부…", icon: "paperclip", perform: pickFilesOnMac),
            MorphComposerAttachAction(id: "paste", title: "클립보드에서 첨부", icon: "doc.on.clipboard", shortcut: "⌘V", perform: pasteAttachmentsFromClipboard),
        ]
        #else
        var items: [MorphComposerAttachAction] = [
            MorphComposerAttachAction(id: "photos", title: "사진 보관함", icon: "photo.on.rectangle", perform: { presentAfterMenu { showPhotoPicker = true } }),
        ]
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            items.append(MorphComposerAttachAction(id: "camera", title: "카메라 촬영", icon: "camera", perform: { presentAfterMenu { showCameraPicker = true } }))
        }
        items.append(MorphComposerAttachAction(id: "files", title: "파일 선택", icon: "folder", perform: { presentAfterMenu { showFileImporter = true } }))
        items.append(MorphComposerAttachAction(id: "paste", title: "클립보드 이미지 붙여넣기", icon: "doc.on.clipboard", perform: pasteAttachmentsFromClipboard))
        return items
        #endif
    }

    private var composerPlaceholder: String {
        if activeRun != nil {
            return state.codeFollowUpMode == .steer ? "진행 중인 작업에 지시하세요" : "다음에 할 작업을 추가하세요"
        }
        return accessModeBinding.wrappedValue == .plan ? "Ask Morph Code to analyze and plan…" : "Ask Morph Code to build, fix, or explain…"
    }

    private func copyText(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = text
        #endif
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

    /// Opens or closes the `@` popover for the word being typed, wherever it is in the text, and searches the
    /// workspace for it.
    private func updateMention(old: String, new: String) {
        popoverHighlightedIndex = 0
        if isApplyingMention {
            isApplyingMention = false
            activeMention = nil
            return
        }
        guard let projectId = activeProject?.id,
              let mention = MorphComposerMention.active(in: new, caret: MorphComposerMention.caret(old: old, new: new)) else {
            activeMention = nil
            return
        }
        activeMention = mention
        let query = mention.searchText
        let threadId = activeThread?.id
        Task {
            await state.searchCodeFiles(projectId: projectId, threadId: threadId, query: query)
        }
    }

    /// Completes the mention at the caret. `@folder` turns it into a folder search and keeps the popover open.
    private func applyMention(_ item: MorphComposerMentionItem) {
        guard let mention = activeMention else { return }
        popoverHighlightedIndex = 0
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
        }
        activeMention = nil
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
        guard !files.isEmpty else { return "@diff(작업 트리의 현재 `git diff` 변경사항)" }
        let names = files.prefix(5).map(\.path).joined(separator: ", ")
        let more = files.count > 5 ? " 외 \(files.count - 5)개" : ""
        return "@diff(현재 `git diff` 변경 파일 \(files.count)개: \(names)\(more))"
    }

    #if os(macOS)
    /// The file panel, as a sheet on the window once the + menu has closed.
    private func pickFilesOnMac() {
        DispatchQueue.main.async {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = Self.attachableTypes
            panel.allowsMultipleSelection = true
            panel.canChooseDirectories = false
            panel.canChooseFiles = true
            panel.prompt = "첨부"
            panel.message = "요청과 함께 보낼 이미지나 파일을 고르세요."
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
            state.showInfo("클립보드에 첨부할 파일이나 이미지가 없습니다.")
            return
        }
        attachImages(picked)
        composerFocused = true
    }
    #else
    private func pasteAttachmentsFromClipboard() {
        let images = UIPasteboard.general.images ?? []
        let picked = images.compactMap { $0.pngData() }.map { MorphPickedImage.data($0, name: nil) }
        guard !picked.isEmpty else {
            state.showInfo("클립보드에 이미지가 없습니다.")
            return
        }
        attachImages(picked)
    }

    private func attachPhotos(_ items: [PhotosPickerItem]) {
        Task {
            var picked: [MorphPickedImage] = []
            for item in items {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    picked.append(.data(data, name: nil))
                }
            }
            if picked.count < items.count {
                state.showError("사진 \(items.count - picked.count)장을 불러오지 못했습니다.")
            }
            attachImages(picked)
        }
    }

    /// Presents a picker on the next main-actor turn without an artificial 350 ms delay.
    private func presentAfterMenu(_ present: @escaping () -> Void) {
        Task { @MainActor in
            await Task.yield()
            present()
        }
    }
    #endif
}

// MARK: - Bound-window draft mirroring

/// Keeps a bound window's composer and the thread's saved draft in step: local edits are written to the draft, and a
/// bump of the thread's draft revision, from something that inserted text elsewhere, reloads it.
private struct BoundDraftSync: ViewModifier {
    let isBound: Bool
    let text: String
    let attachments: [CodeImageAttachment]
    let revision: Int
    let persist: () -> Void
    let reload: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: text) { _, _ in
                if isBound { persist() }
            }
            .onChange(of: attachments) { _, _ in
                if isBound { persist() }
            }
            .onChange(of: revision) { _, _ in
                if isBound { reload() }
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
            if let usage = state.codeThreadUsage[thread.id], usage.contextWindow > 0 {
                CodeContextUsageMeter(
                    state: state,
                    thread: thread,
                    usage: usage,
                    isLocal: state.isLocalCodeThread(thread.id),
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
            Segment(id: "system", label: "시스템", tokens: breakdown.systemTokens ?? 0, tint: AnymorphColor.fgQuaternary),
            Segment(id: "tools", label: "도구", tokens: breakdown.toolTokens ?? 0, tint: AnymorphColor.fgTertiary),
            Segment(id: "cache", label: "캐시", tokens: breakdown.cacheTokens ?? 0, tint: AnymorphColor.fgDisabled),
            Segment(id: "conversation", label: "대화", tokens: breakdown.conversationTokens ?? 0, tint: AnymorphColor.fgSecondary),
        ]
        return parts.contains { $0.tokens > 0 } ? parts : []
    }

    static func costLabel(_ usd: Double) -> String {
        if usd < 0.001 { return "< $0.001" }
        if usd < 1 { return String(format: "$%.3f", usd) }
        return String(format: "$%.2f", usd)
    }

    var body: some View {
        MorphDropdown(placement: placement, width: 300, name: "code-context") {
            details
            MorphMenuDivider()
            MorphMenuItem(
                "지금 압축",
                subtitle: "CLI 기본 방식으로 압축합니다",
                icon: .symbol("arrow.down.right.and.arrow.up.left"),
                trailing: "/compact",
                isEnabled: !state.isCompactingCodeThread
            ) {
                Task { await state.compactCodeThread(threadId: thread.id) }
            }
        } label: {
            label
        }
        .help("컨텍스트 \(percent)% · \(MorphCodeContextMeter.tokens(usage.contextTokens))/\(MorphCodeContextMeter.tokens(usage.contextWindow)) · 자세히 보기")
        .accessibilityLabel("컨텍스트 \(percent)% 사용")
        .accessibilityHint("구성과 비용을 엽니다")
    }

    private var label: some View {
        ZStack {
            if state.isCompactingCodeThread {
                ProgressView().controlSize(.mini)
            } else {
                Circle().stroke(AnymorphColor.strokeBase, lineWidth: 2)
                Circle()
                    .trim(from: 0, to: usage.contextFraction)
                    .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        }
        .frame(width: 14, height: 14)
        .frame(width: 28, height: 28)
        .contentShape(Rectangle())
        .modifier(MorphComposerHoverPlate())
    }

    /// The usage the menu opens on, inset to line up with the menu's rows.
    private var details: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("컨텍스트")
                    .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
                Spacer(minLength: 12)
                Text("\(percent)% 사용")
                    .anymorphText(.callout, weight: .emphasis, color: usage.contextFraction > 0.75 ? AnymorphColor.caution : AnymorphColor.fgSecondary, tabular: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                compositionBar
                Text("\(usage.contextTokens.formatted()) / \(usage.contextWindow.formatted()) 토큰")
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
            }

            if !segments.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(segments) { segment in
                        legendRow(segment)
                    }
                }
            }

            AnymorphDivider()

            VStack(alignment: .leading, spacing: 6) {
                if cost > 0 {
                    detailRow("누적 비용 (추정)", value: Self.costLabel(cost))
                }
                detailRow(
                    "입력 · 출력",
                    value: "\(MorphCodeContextMeter.tokens(usage.inputTokens)) · \(MorphCodeContextMeter.tokens(usage.outputTokens))"
                )
                if let cacheRead = usage.cacheReadTokens, cacheRead > 0 {
                    detailRow("캐시 읽기", value: MorphCodeContextMeter.tokens(cacheRead))
                }
                if let reasoning = usage.reasoningTokens, reasoning > 0 {
                    detailRow("사고 토큰 (컨텍스트 제외)", value: MorphCodeContextMeter.tokens(reasoning))
                }
            }

            AnymorphDivider()

            VStack(alignment: .leading, spacing: 2) {
                Text(autoCompactTitle)
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgSecondary)
                Text(autoCompactDetail)
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(11)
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
        .frame(height: 8)
        .background(Capsule().fill(AnymorphColor.bgSurface))
        .clipShape(Capsule())
        .accessibilityHidden(true)
    }

    private func legendRow(_ segment: Segment) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: AnymorphRadius.xxs, style: .continuous)
                .fill(segment.tint)
                .frame(width: 8, height: 8)
            Text(segment.label)
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
            Spacer(minLength: 8)
            Text(MorphCodeContextMeter.tokens(segment.tokens))
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func detailRow(_ title: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
            Spacer(minLength: 8)
            Text(value)
                .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary, tabular: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var autoCompactTitle: String {
        guard let config = state.codeHarnessConfig else { return "자동 압축" }
        guard config.autoCompactEnabled ?? true else { return "자동 압축 꺼짐" }
        return "자동 압축 \(CodeHarnessConfig.tokenLimitLabel(config.effectiveAutoCompactTokens))"
    }

    private var autoCompactDetail: String {
        guard let config = state.codeHarnessConfig else { return "설정을 불러오는 중입니다." }
        guard config.autoCompactEnabled ?? true else { return "설정에서 켤 수 있습니다." }
        return "컨텍스트가 \(CodeHarnessConfig.tokenLimitLabel(config.effectiveAutoCompactTokens)) 토큰에 이르면 자동 압축합니다. 창이 더 작은 모델은 창 크기 기준을 따릅니다."
    }
}

// MARK: - iOS Haptic Feedback

@MainActor
enum MorphHaptics {
    static func light() {
        #if os(iOS)
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()
        #endif
    }

    static func medium() {
        #if os(iOS)
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.impactOccurred()
        #endif
    }

    static func success() {
        #if os(iOS)
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)
        #endif
    }

    static func error() {
        #if os(iOS)
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.error)
        #endif
    }
}

private struct MorphCodeOlderAnchorRequest: Equatable {
    let threadId: String
    let messageId: String
    let seq: Int
}

/// Per-thread conversation scroll container keyed by `threadId`. Giving each opened thread its own `ScrollView`,
/// `ScrollPosition`, tail render window, and `MorphConversationScroll` state keeps warm threads instant to revisit
/// while capping cold opens to the recent viewport-filling tail.
private struct MorphCodeThreadScrollView<Content: View>: View {
    let threadId: String
    let isActive: Bool
    var isActiveCheck: (() -> Bool)? = nil
    let messageIdsProvider: () -> [String]
    let submitScrollTrigger: Int
    let activeFindMatch: String?
    let olderAnchorRequest: MorphCodeOlderAnchorRequest?
    @ViewBuilder let content: (_ visibleLimit: Int, _ revealLocalOlder: @escaping (String?) -> Void, _ expandForServerLoad: @escaping () -> Void) -> Content
    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    @State private var visibleMessageLimit = CodeMessageRenderWindow.defaultInitialLimit
    @State private var pauseFollowTrigger = 0

    private var currentlyActive: Bool {
        isActive && (isActiveCheck?() ?? true)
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
                        visibleMessageLimit = max(visibleMessageLimit, ids.count) + 80
                    }
                )
            }
            .morphConversationScroll(
                $scrollPosition,
                conversationID: threadId,
                animatedScrollTrigger: submitScrollTrigger,
                pauseFollowTrigger: pauseFollowTrigger,
                isActive: isActive,
                isActiveCheck: isActiveCheck
            )
            #if os(iOS)
            // Any drag on the conversation puts the keyboard away. Following the finger (`.interactively`) only starts
            // once the finger reaches the keyboard, below the composer, so a swipe felt stuck.
            .scrollDismissesKeyboard(.immediately)
            #endif
            .onChange(of: activeFindMatch) { _, matchId in
                guard currentlyActive, let matchId else { return }
                pauseFollowTrigger += 1
                let ids = messageIdsProvider()
                if let idx = ids.firstIndex(of: matchId) {
                    let needed = CodeMessageRenderWindow.limitToInclude(
                        index: idx,
                        totalCount: ids.count,
                        currentLimit: visibleMessageLimit
                    )
                    if needed > visibleMessageLimit {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) {
                            visibleMessageLimit = needed
                        }
                    }
                }
                Task { @MainActor in
                    await Task.yield()
                    withAnimation(AnymorphMotion.base) {
                        proxy.scrollTo(matchId, anchor: .center)
                    }
                }
            }
            .onChange(of: olderAnchorRequest) { _, request in
                guard currentlyActive, let request, request.threadId == threadId else { return }
                pauseFollowTrigger += 1
                proxy.scrollTo(request.messageId, anchor: .top)
            }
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

/// Lightweight O(1)-comparable key for a thread's historical message list. Intentionally excludes `isActive`
/// and streaming token entries so warm thread switches and live deltas skip message-list diffing completely.
private struct MorphCodeMessageListKey: Equatable {
    let threadId: String?
    let messagesRevision: Int
    let visibleLimit: Int
    let hidingMessageId: String?
    let hasLiveRun: Bool
    let hasMoreFromServer: Bool
    let isLoadingOlder: Bool
    let isPlanMode: Bool
    let hasPendingPlanApproval: Bool
    let isCompactWidth: Bool
    let approvalSignature: [String]
    let editingMessageId: String?
    let editingText: String
    let editRestoresFiles: Bool
    let copiedMessageId: String?
    let findQuery: String
    let activeFindMatch: String?
    let expandedApprovalDetailIds: Set<String>
    let feedbackApprovalId: String?
    let approvalFeedback: String
    let scheduleCount: Int
    let modelCatalogCount: Int
}

/// Equatable boundary around a thread's historical message list.
private struct MorphCodeMessageListView<Content: View>: View, Equatable {
    let key: MorphCodeMessageListKey
    @ViewBuilder let content: () -> Content

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.key == rhs.key
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
    }
}

/// Value-equality key for a single stored message row inside `MorphCodeWorkspaceView`.
private struct MorphCodeMessageRowKey: Equatable {
    let message: CodeMessage
    let previousCreatedAt: String?
    let isLatestReply: Bool
    let isEditing: Bool
    let editingText: String
    let editRestoresFiles: Bool
    let isCopied: Bool
    let isFindMatch: Bool
    let isActiveFindMatch: Bool
    let canEdit: Bool
    let isPlanMode: Bool
    let hasPendingPlanApproval: Bool
    let isCompactWidth: Bool
    let expandedApprovalDetailIds: Set<String>
    let feedbackApprovalId: String?
    let approvalFeedback: String
    let approvalStates: [String]
    let revertTargets: [String]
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

#if os(iOS)
private struct MorphCameraPicker: UIViewControllerRepresentable {
    let onCapture: (Data?) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(onCapture: onCapture, dismiss: dismiss)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onCapture: (Data?) -> Void
        let dismiss: DismissAction

        init(onCapture: @escaping (Data?) -> Void, dismiss: DismissAction) {
            self.onCapture = onCapture
            self.dismiss = dismiss
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onCapture(nil)
            dismiss()
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            let image = (info[.editedImage] ?? info[.originalImage]) as? UIImage
            let data = image?.jpegData(compressionQuality: 0.88)
            onCapture(data)
            dismiss()
        }
    }
}
#endif

/// Quiet monochrome sync pill shown in header bars (macOS / iPad) or centered above the compact iPhone composer
/// while a thread with existing messages or a live turn is syncing updates from remote.
struct MorphCodeInlineSyncIndicator: View {
    @Bindable var state: MorphAppState
    var threadId: String? = nil
    var floating: Bool = false
    @State private var delayedVisible = false

    private var resolvedThreadId: String? {
        if let threadId { return threadId }
        guard state.appMode == .code, state.codeDestination == .threads else { return nil }
        return state.selectedCodeThread?.id
    }

    private var indicator: (label: String, immediate: Bool)? {
        guard let tid = resolvedThreadId else { return nil }
        let run = state.codeLiveRuns[tid]
        let msgs = state.codeMessagesByThread[tid] ?? []
        let hidingId = run?.pendingPrompt != nil ? run?.submittedMessageId : nil
        let hasMessages = hidingId == nil ? !msgs.isEmpty : msgs.contains { $0.id != hidingId }
        let presentation = CodeThreadSyncPresentation.resolve(
            hasMessages: hasMessages,
            hasActiveRun: run != nil,
            isLoading: state.codeLoadingMessageThreadIds.contains(tid),
            hasSyncedOnce: state.codeSyncedMessageThreadIds.contains(tid),
            loadError: state.codeMessageLoadErrorByThread[tid],
            source: state.codeThreadSyncSource(for: tid)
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

    private func pill(label: String) -> some View {
        HStack(spacing: 5) {
            MorphSyncIcon(size: floating ? 11 : 10.5, color: AnymorphColor.fgSecondary)
            MorphShimmerText(label, scale: floating ? .footnote : .caption, weight: .emphasis)
        }
        .padding(.horizontal, floating ? 11 : 9)
        .frame(height: floating ? 26 : 24)
        .background(Capsule().fill(floating ? AnymorphColor.menuSurface : AnymorphColor.bgSubtle))
        .overlay(Capsule().strokeBorder(floating ? AnymorphColor.menuStroke : AnymorphColor.strokeLight, lineWidth: 1))
        .shadow(color: floating ? AnymorphColor.composerShadow : .clear, radius: floating ? 8 : 0, y: floating ? 2 : 0)
        .fixedSize()
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
    }
}
