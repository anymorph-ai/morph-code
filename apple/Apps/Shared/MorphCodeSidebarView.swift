import SwiftUI
import UniformTypeIdentifiers
import MorphCore
import AppKit

/// Morph Code sidebar (macOS, iPad) and home list (iPhone): threads grouped by fixed user-ordered folder projects
/// (drag-and-drop reorderable), sorted inside each folder by triage priority (awaiting action → failed → running →
/// completed → calm idle), with folder update indicators, darker 2×2 running spinners, semantic status dots, and
/// Scheduled, Feedback, and Settings rows in the footer.
public struct MorphCodeSidebarView: View {
    @Bindable var state: MorphAppState
    var onOpen: () -> Void
    @Environment(\.morphSidebarPlacement) private var placement
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var workingMotion
    @State private var workingOrder: [String] = []
    /// Only the single thread actively entering the Working section carries `.matchedGeometryEffect`,
    /// allowing `LazyVStack` on macOS without mispositioning off-screen rows.
    @State private var transitioningWorkingThreadId: String?
    @State private var workingTransitionClearTask: Task<Void, Never>?
    @State private var groupingCache = CodeSidebarGroupingCache()
    @State private var folderDragContext = FolderDragContext()
    @Environment(\.openWindow) private var openWindow
    @State private var openedEmptyFolders: Set<String> = []
    @State private var query = ""
    @State private var showsPausedSchedules = false
    @State private var projectPendingDelete: CodeProject?
    /// Project id whose folder icon & color customizer popover is currently open.
    @State private var projectEditingIconId: String?
    /// The scheduled task or workflow a right-click asked to remove, waiting for the member to confirm.
    @State private var schedulePendingDelete: CodeSchedule?
    @State private var workflowPendingDelete: CodeWorkflowDefinition?
    /// Project id currently being dragged to reorder folders.
    @State private var draggingProjectId: String?
    /// Active insertion boundary and owning drop target while dragging a folder.
    @State private var folderDropState: FolderDropState?
    /// The thread picked in the archive, opened once the archive has closed.
    @State private var archivedThreadToOpen: CodeThread?

    public init(state: MorphAppState, onOpen: @escaping () -> Void = {}) {
        self.state = state
        self.onOpen = onOpen
    }

    private var projects: [CodeProject] {
        state.codeFolderProjects
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Threads that runs of a routine scheduled task made. They live in 예약됨 (and surface in 다시보기 when pending review);
    /// once their task is deleted they go back to their project.
    private var scheduledRunThreads: [CodeThread] {
        let scheduleIds = Set(state.visibleRoutineCodeSchedules.map(\.id))
        return state.listedCodeThreads.filter { thread in
            thread.scheduleId.map(scheduleIds.contains) ?? false
        }
    }

    private var archiveMenuBadgeCount: Int {
        state.archivedCodeThreads.count + state.snoozedCodeThreads.count
    }

    public var body: some View {
        let runThreads = scheduledRunThreads
        VStack(spacing: 0) {
            if state.isCodeScheduledOpen {
                scheduledHeader
                scheduledList
                    .morphListTextSize()
                    .codeScheduleDeleteDialog(state: state, item: $schedulePendingDelete)
                    .codeWorkflowDeleteDialog(state: state, item: $workflowPendingDelete)
            } else {
                HStack(spacing: 6) {
                    AnymorphTextField(L("Search threads and chats"), text: $query, leadingSystemImage: "magnifyingglass", appearance: .sidebarFilled)
                    newThreadMenu
                }
                .padding(.leading, CGFloat(CodeSidebarActionMetrics.searchRowLeadingInset))
                .padding(.trailing, CGFloat(Self.actionMetrics.searchRowTrailingInset))
                .padding(.top, 4)
                .padding(.bottom, 8)

                threadList(scheduledRunIds: Set(runThreads.map(\.id)))
                    .morphListTextSize()
            }

            footer(scheduledRunThreads: runThreads)
                .morphListTextSize()
        }
        .background(placement.background.ignoresSafeArea())
        .codeThreadGroupNameDialog(state: state)
        .onChange(of: query) { _, newValue in
            // In-memory `codeCatalogIndex.search` filters instantaneously on every keystroke;
            // debounce local SQLite FTS5 message-body search by 110ms to avoid per-keystroke disk churn.
            state.codeSidebarSearchTask?.cancel()
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                state.codeSidebarSearchTask = nil
                state.runCodeFullTextSearch(query: "")
            } else {
                state.codeSidebarSearchTask = Task {
                    try? await Task.sleep(for: .milliseconds(110))
                    guard !Task.isCancelled else { return }
                    state.runCodeFullTextSearch(query: newValue)
                }
            }
        }
        .onChange(of: state.isCommandPalettePresented) { _, isOpen in
            // ⌘K shares the search results; its own query is gone once it closes.
            if !isOpen {
                state.codeSidebarSearchTask?.cancel()
                state.codeSidebarSearchTask = nil
                if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    state.runCodeFullTextSearch(query: query)
                } else if !state.codeSearchHits.isEmpty {
                    state.runCodeFullTextSearch(query: "")
                }
            }
        }
        .morphDialog(item: $projectPendingDelete) { project in
            MorphDialogContent(
                title: L("Delete Project?"),
                message: L("All threads in “%@” will be deleted. Files in the folder will not be affected.", project.name),
                confirmTitle: L("Delete Project"),
                isDestructive: true
            ) { _ in
                await state.deleteCodeProject(id: project.id)
            }
        }
        .sheet(isPresented: $state.isCodeArchivePresented, onDismiss: openArchivedThread) {
            MorphCodeArchiveView(state: state) { thread in
                archivedThreadToOpen = thread
                state.isCodeArchivePresented = false
            }
        }
        .sheet(isPresented: $state.isCLISessionImportSheetPresented) {
            MorphCLISessionImportSheet(state: state)
        }
    }

    private static let isTouchPlatform = false

    private static var actionMetrics: CodeSidebarActionMetrics {
        CodeSidebarActionMetrics.resolve(isTouchPlatform: isTouchPlatform)
    }

    private static var folderRowHeight: CGFloat {
        CGFloat(CodeSidebarProjectSpacing.folderRowHeight(isTouchPlatform: isTouchPlatform))
    }

    /// The top creation menu: starts a new thread in a picked project, adds a local folder, or imports a local CLI
    /// session.
    private var newThreadMenu: some View {
        let metrics = Self.actionMetrics
        return Menu {
            MorphCodeProjectMenuItems(state: state) { projectId in
                state.startNewCodeThread(projectId: projectId)
                onOpen()
            }
            Divider()
            Button {
                state.isCLISessionImportSheetPresented = true
            } label: {
                Label(
                    L("Import local CLI session"),
                    systemImage: "square.and.arrow.down"
                )
                Text(verbatim: "Claude Code · Codex")
            }
            .morphMenuShortcut("i", modifiers: [.command, .shift])
        } label: {
            Image(systemName: metrics.createMenuSymbol)
                .font(.system(size: CGFloat(metrics.createMenuIconSize), weight: .regular))
                .foregroundStyle(AnymorphColor.fgSecondary)
                .frame(width: CGFloat(metrics.createMenuButtonSize), height: CGFloat(metrics.createMenuButtonSize))
                .modifier(MorphComposerHoverPlate(cornerRadius: AnymorphRadius.xxxl, hoverFill: AnymorphColor.sidebarHover))
        }
        .morphNativeMenuButton(name: "code-new-thread")
        .fixedSize()
        .help(L("New Thread or Project (⌘N)"))
        .accessibilityLabel(L("New Thread or Project"))
    }

    /// A list, so rows take swipe actions and the phone's list pulls to refresh: the folder projects in fixed user
    /// order with triage-sorted threads inside each folder, less the runs 예약됨 keeps.
    private func threadList(scheduledRunIds runIds: Set<String>) -> some View {
        let snoozeTick = state.snoozeClockTick
        let catalog = state.codeCatalogIndex
        let listedUnder = state.codeListedProjectIds
        let isSearching = !trimmedQuery.isEmpty
        let reviewThreads = isSearching ? [] : state.reviewCodeThreads
        let currentProjects = projects
        let listedThreads = state.listedCodeThreads
        let archivedThreads = state.archivedCodeThreads
        let searchHits = isSearching ? state.codeSearchHits : []
        let collapsedIds = state.collapsedCodeProjectIds
        let currentOpenedEmptyFolders = openedEmptyFolders
        let currentWorkingOrder = workingOrder

        let grouped = groupingCache.resolve(
            catalog: catalog,
            projects: currentProjects,
            listedThreads: listedThreads,
            archivedThreads: archivedThreads,
            reviewThreads: reviewThreads,
            scheduledRunIds: runIds,
            listedUnder: listedUnder,
            trimmedQuery: trimmedQuery,
            searchHits: searchHits,
            collapsedProjectIds: collapsedIds,
            openedEmptyFolders: currentOpenedEmptyFolders,
            stickyTriageThreadId: state.stickyTriageThreadId,
            stickyTriageStatus: state.stickyTriageStatus,
            snoozeClockTick: snoozeTick,
            workingOrder: currentWorkingOrder,
            isWorking: { state.isCodeThreadWorking($0) }
        )

        let snippets = grouped.snippets
        let pinned = grouped.pinned
        let archivedSearchMatches = grouped.archivedSearchMatches
        let workingThreads = grouped.workingThreads
        let order = grouped.workingOrderIds
        let workingIds = grouped.workingIds
        let visibleProjectSections = grouped.visibleProjectSections
        let orderedProjectIds = grouped.orderedProjectIds
        let activeProjectKeys = grouped.activeProjectKeys

        let workingSectionMotion = WorkingSectionMotion(
            ids: workingIds,
            order: order,
            previousOrder: $workingOrder,
            transitioningThreadId: $transitioningWorkingThreadId,
            clearTask: $workingTransitionClearTask,
            searching: isSearching
        )
        let canReorderProjects = !isSearching && visibleProjectSections.count > 1
        folderDragContext.canReorder = canReorderProjects
        folderDragContext.orderedProjectIds = orderedProjectIds
        let currentState = state
        folderDragContext.onCommit = { sourceId, insertionIndex in
            withAnimation(AnymorphMotion.fast) {
                currentState.reorderCodeProject(moving: sourceId, toInsertionIndex: insertionIndex)
            }
        }
        let activeInsertionIndex: Int? = {
            guard canReorderProjects,
                  let drop = folderDropState,
                  let sourceId = draggingProjectId,
                  CodeProject.canReorder(
                      current: orderedProjectIds,
                      moving: sourceId,
                      toInsertionIndex: drop.insertionIndex
                  ) else {
                return nil
            }
            return drop.insertionIndex
        }()
        let hasGroupsSection = trimmedQuery.isEmpty && !currentProjects.isEmpty && !state.codeThreadGroups.isEmpty
        let hasPrecedingSection = !reviewThreads.isEmpty || !pinned.isEmpty || hasGroupsSection
        let listContent = Group {
            if !reviewThreads.isEmpty {
                reviewSectionHeader(count: reviewThreads.count)
                    .sidebarListRow(top: Self.isTouchPlatform ? 10 : 6, bottom: Self.isTouchPlatform ? 2 : 1)
                    .sidebarRowTransition(reduceMotion: reduceMotion)
                ForEach(reviewThreads) { thread in
                    let reviewProjectName = catalog.projectName(for: thread)
                    let isTransitioning = transitioningWorkingThreadId == thread.id
                    let isSelectedForWorking = isTransitioning && state.selectedCodeThreadId == thread.id
                    CodeSidebarReviewRowScope(
                        state: state,
                        thread: thread,
                        subtitle: reviewSubtitle(for: thread, projectName: reviewProjectName),
                        projectAppearance: reviewProjectName != nil ? state.codeProjectAppearance(forProjectId: thread.projectId) : nil,
                        onOpen: onOpen
                    )
                    .sidebarListRow(leading: 8)
                    .workingSessionSource(
                        thread.id,
                        selected: isSelectedForWorking,
                        isTransitioning: isTransitioning,
                        reduceMotion: reduceMotion,
                        in: workingMotion
                    )
                }
            }
            if !pinned.isEmpty {
                pinnedSectionHeader(count: pinned.count)
                    .sidebarListRow(top: Self.isTouchPlatform ? 10 : 6, bottom: Self.isTouchPlatform ? 2 : 1)
                    .sidebarRowTransition(reduceMotion: reduceMotion)
                ForEach(Array(pinned.enumerated()), id: \.element.id) { index, entry in
                    let parentProjectId = nearestRootProjectId(before: index, in: pinned)
                    let showsProjectSubtitle = !Self.isTouchPlatform || CodeSidebarPinnedRowPolicy.showsProjectSubtitle(
                        entryDepth: entry.depth,
                        projectId: entry.thread.projectId,
                        parentProjectId: parentProjectId
                    )
                    let projectName = showsProjectSubtitle ? catalog.projectName(for: entry.thread) : nil
                    let snippet = threadSearchSnippet(for: entry.thread, snippets: snippets)
                    let spacing = threadRowSpacing(
                        at: index,
                        in: pinned,
                        hasSubtitle: !(projectName ?? "").isEmpty || !(snippet ?? "").isEmpty
                    )
                    threadRow(
                        entry,
                        searchSnippet: snippet,
                        rowVerticalPadding: CGFloat(spacing.verticalPadding),
                        inPinnedSection: true,
                        projectName: projectName
                    )
                    .sidebarListRow(leading: 8, top: CGFloat(spacing.topInset), bottom: CGFloat(spacing.bottomInset))
                    .sidebarRowTransition(reduceMotion: reduceMotion)
                }
            }
            // Groups shows once the member has made one; until then a thread's menu starts the first group.
            if hasGroupsSection {
                MorphCodeThreadGroupsSection(state: state, onOpen: onOpen)
                    .sidebarListRow(top: Self.isTouchPlatform ? 10 : 6)
            }
            if currentProjects.isEmpty {
                MorphSidebarRow(L("Add Folder"), action: { state.pickCodeFolder() }) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                        .frame(width: 18)
                }
                .sidebarListRow(top: 6)
            } else {
                ForEach(Array(visibleProjectSections.enumerated()), id: \.element.id) { index, section in
                    projectRows(
                        section,
                        sectionIndex: index,
                        sectionCount: visibleProjectSections.count,
                        hasPrecedingSection: hasPrecedingSection,
                        previousProjectId: index > 0 ? visibleProjectSections[index - 1].project.id : nil,
                        nextProjectId: index + 1 < visibleProjectSections.count ? visibleProjectSections[index + 1].project.id : nil,
                        canReorder: canReorderProjects,
                        activeInsertionIndex: activeInsertionIndex,
                        snippets: snippets
                    )
                }
            }
            MorphCodeWorkingSection(state: state, threads: workingThreads, motion: workingMotion, onOpen: onOpen)
                .sidebarListRow(top: 6)
            if archivedSearchMatches > 0 {
                Button {
                    state.isCodeArchivePresented = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "archivebox")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AnymorphColor.fgTertiary)
                        Text(L("View %@ matching archived threads", archivedSearchMatches))
                            .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(AnymorphColor.fgQuaternary)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .sidebarListRow(top: 8)
            }
        }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                listContent
            }
            .padding(.bottom, 16)
            .morphMacScrollLineStep(36)
            .modifier(workingSectionMotion)
            .animation(reduceMotion ? nil : AnymorphMotion.base, value: listedThreads.count)
            .animation(reduceMotion ? nil : AnymorphMotion.fast, value: orderedProjectIds)
        }
        .scrollIndicators(.never)
        .onChange(of: trimmedQuery.isEmpty ? activeProjectKeys : nil) { _, populated in
            if let populated, !openedEmptyFolders.isEmpty {
                openedEmptyFolders.subtract(populated)
            }
        }
        .onHover { _ in
            clearStaleFolderDragIfMouseReleased()
        }
    }

    // MARK: - 다시보기 (Review Queue)

    private func reviewSectionHeader(count: Int) -> some View {
        HStack(spacing: 6) {
            Text(L("Review"))
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
            Text("\(count)")
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, tabular: true)
            Spacer(minLength: 4)
            if count > 1 {
                Button(L("Dismiss All")) {
                    Task { await state.dismissAllCodeThreadReviews() }
                }
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                .buttonStyle(.morphPlain)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
    }

    private func reviewSubtitle(for thread: CodeThread, projectName: String?) -> String {
        let reasonText: String
        switch thread.parsedReviewReason {
        case .scheduledRun:
            if let sched = state.codeSchedule(id: thread.reviewScheduleId ?? thread.scheduleId) {
                reasonText = L("Scheduled Run · %@", sched.title)
            } else {
                reasonText = L("Scheduled Run")
            }
        case .snoozeWakeup:
            if let sched = state.codeSchedule(id: thread.reviewScheduleId) {
                reasonText = L("Wakeup · %@", sched.title)
            } else {
                reasonText = L("Snooze Wakeup")
            }
        case .snoozeInterrupted:
            reasonText = L("Woke Early · Needs You")
        case .snoozeExpired, nil:
            reasonText = L("Returned from Snooze")
        }
        return [projectName, reasonText].compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: - 예약됨

    /// 예약됨 above Feedback and Settings in the footer. It reads as open while a task or one of
    /// its runs is. Shows the highest-priority status indicator among its active runs.
    private func scheduledEntry(scheduledRunThreads runThreads: [CodeThread]) -> some View {
        let catalog = state.codeCatalogIndex
        let summary = CodeProjectFolderSummary.summarize(
            runThreads,
            signals: { catalog.signals(for: $0.id) }
        )
        let status = summary.headerStatus(isExpanded: false)
        let activeCount = state.activeVisibleCodeScheduleCount + state.codeWorkflows.filter(\.enabled).count
        let pendingInputCount = state.pendingWorkflowInputCount
        return MorphSidebarRow(
            L("Scheduled"),
            isSelected: state.isCodeScheduledOpen,
            action: { state.openCodeScheduled() },
            leading: {
                Image(systemName: "clock")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .frame(width: 18)
            },
            trailing: {
                if let status {
                    if status == .running {
                        CodeThreadRow.spinner
                    } else {
                        CodeThreadRow.statusDot(status)
                    }
                } else if pendingInputCount > 0 {
                    Text("\(pendingInputCount)")
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgPrimary, tabular: true)
                } else if activeCount > 0 {
                    Text("\(activeCount)")
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary, tabular: true)
                }
            }
        )
    }

    /// 예약됨's title over its list, with the way back to the projects and a trailing `+` to create a new schedule.
    private var scheduledHeader: some View {
        let metrics = Self.actionMetrics
        return HStack(spacing: 4) {
            Button {
                Task { await state.closeCodeScheduled() }
            } label: {
                Image(systemName: "chevron.left")
            }
            .morphRound(diameter: 28)
            .help(L("Back to Projects"))
            .accessibilityLabel(L("Back to Projects"))
            Text(L("Scheduled"))
                .anymorphText(.headline, weight: .strong, color: AnymorphColor.fgPrimary)
            Spacer(minLength: 0)
            Button {
                state.editCodeSchedule()
            } label: {
                Image(systemName: metrics.createMenuSymbol)
                    .font(.system(size: CGFloat(metrics.createMenuIconSize), weight: .regular))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .frame(width: CGFloat(metrics.createMenuButtonSize), height: CGFloat(metrics.createMenuButtonSize))
                    .modifier(MorphComposerHoverPlate(cornerRadius: AnymorphRadius.xxxl, hoverFill: AnymorphColor.sidebarHover))
            }
            .buttonStyle(.morphPlain)
            .fixedSize()
            .help(L("New Schedule"))
            .accessibilityLabel(L("New Schedule"))
        }
        .padding(.leading, 10)
        .padding(.trailing, CGFloat(metrics.searchRowTrailingInset))
        .frame(height: max(32, CGFloat(metrics.createMenuButtonSize)))
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    /// 예약됨's list: all active tasks (including one-shot thread wakeups), paused routine tasks, and workflows.
    private var scheduledList: some View {
        let schedules = state.visibleCodeSchedules
        let active = schedules.filter(\.enabled)
        let paused = schedules.filter { !$0.enabled }
        let listContent = Group {
            if !active.isEmpty {
                sectionCaption(L("Active"))
                    .sidebarListRow(top: 4)
                ForEach(active) { schedule in
                    scheduleRow(schedule)
                        .sidebarListRow()
                }
            }
            if !paused.isEmpty {
                Button {
                    showsPausedSchedules.toggle()
                } label: {
                    HStack(spacing: 4) {
                        sectionCaption(L("Off__v2"))
                        Text("\(paused.count)")
                            .anymorphText(.caption, color: AnymorphColor.fgTertiary, tabular: true)
                        Spacer()
                        Image(systemName: showsPausedSchedules ? "chevron.down" : "chevron.forward")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(AnymorphColor.fgTertiary)
                            .padding(.trailing, 10)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .accessibilityValue(showsPausedSchedules ? L("Expanded") : L("Collapsed"))
                .onChange(of: state.selectedCodeSchedule?.id, initial: true) { _, id in
                    if paused.contains(where: { $0.id == id }) { showsPausedSchedules = true }
                }
                .sidebarListRow(top: 10)
                if showsPausedSchedules {
                    ForEach(paused) { schedule in
                        scheduleRow(schedule)
                            .sidebarListRow()
                    }
                }
            }
            sectionCaption(L("Workflows"))
                .sidebarListRow(top: 12)
            MorphSidebarRow(L("New Workflow"), action: { state.editCodeWorkflow() }) {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .frame(width: 18)
            } trailing: {
                EmptyView()
            }
            .sidebarListRow()
            ForEach(state.codeWorkflows) { workflow in
                workflowRow(workflow)
                    .sidebarListRow()
            }
        }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                listContent
            }
            .padding(.bottom, 16)
            .morphMacScrollLineStep(36)
        }
        .scrollIndicators(.never)
    }

    /// A workflow by its name, with its trigger and whether it is off. Shows how many runs wait on an answer, or a
    /// spinner while one is running.
    private func workflowRow(_ workflow: CodeWorkflowDefinition) -> some View {
        let runs = state.codeWorkflowRuns(for: workflow.id)
        let waiting = runs.filter(\.needsInput).count
        let isActive = runs.contains { $0.status == .running || $0.status == .queued }
        let subtitle = ([
            workflow.triggerType == .webhook ? L("Webhook") : L("Manual"),
            workflow.enabled ? nil : L("Off__v2"),
        ] as [String?]).compactMap { $0 }.joined(separator: " · ")
        return MorphSidebarRow(
            workflow.name,
            subtitle: subtitle,
            isSelected: state.codeDestination == .scheduled && state.selectedCodeWorkflow?.id == workflow.id,
            action: {
                state.openCodeWorkflow(workflow.id)
                onOpen()
            },
            leading: { EmptyView() },
            trailing: {
                if waiting > 0 {
                    Text("\(waiting)")
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgPrimary, tabular: true)
                } else if isActive {
                    CodeThreadRow.spinner
                }
            }
        )
        .contextMenu {
            CodeWorkflowMenuItems(state: state, workflow: workflow, showsEdit: true) {
                workflowPendingDelete = workflow
            }
        }
    }

    /// A task by its name, with when it runs next and how often, or its full rule once turned off. Shows the
    /// highest-priority status indicator among its runs.
    private func scheduleRow(_ schedule: CodeSchedule) -> some View {
        let runs = state.codeRunThreads(of: schedule)
        let summary = CodeProjectFolderSummary.summarize(
            runs,
            signals: { state.codeThreadSignals(for: $0) }
        )
        let status = summary.headerStatus(isExpanded: false)
        let isOpen = state.codeDestination == .scheduled
            ? state.selectedCodeSchedule?.id == schedule.id
            : state.selectedCodeThread?.scheduleId == schedule.id
        let when: [String?] = schedule.enabled
            ? [MorphCodeScheduledView.runTime(schedule.nextRunAt), CodeScheduleCadence.shortLabel(for: schedule)]
            : [CodeScheduleCadence.label(for: schedule)]
        return MorphSidebarRow(
            schedule.title,
            subtitle: when.compactMap { $0 }.joined(separator: " · "),
            isSelected: isOpen,
            action: {
                state.openCodeScheduled(schedule.id)
                onOpen()
            },
            leading: { EmptyView() },
            trailing: {
                if let status {
                    if status == .running {
                        CodeThreadRow.spinner
                    } else {
                        CodeThreadRow.statusDot(status)
                    }
                }
            }
        )
        .contextMenu {
            CodeScheduleMenuItems(state: state, schedule: schedule, showsEdit: true) {
                schedulePendingDelete = schedule
            }
        }
    }

    private func pinnedSectionHeader(count: Int) -> some View {
        sectionCaption(L("Pinned"))
    }

    private func sectionDividerRow(top: CGFloat = 8, bottom: CGFloat = 4) -> some View {
        AnymorphDivider()
            .padding(.horizontal, 10)
            .sidebarListRow(leading: 8, top: top, bottom: bottom)
    }

    private func sectionCaption(_ title: String) -> some View {
        Text(title)
            .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
            .padding(.horizontal, 10)
            .frame(height: 24)
    }

    /// The sidebar's two columns, measured from a row's plate (8pt in from the sidebar's edge): icons 10pt in, where
    /// `MorphSidebarRow` pads its content, and text 38pt in, after an 18pt icon and the row's 10pt gap. Project folders
    /// and their threads, the threads of Groups and Working, 다시보기, 예약됨 and 리포트 all start their text on that line.
    static let iconColumnLeading: CGFloat = 10
    static let iconColumnWidth: CGFloat = 18
    static let iconTextGap: CGFloat = 10
    static let projectTextInset: CGFloat = iconColumnLeading + iconColumnWidth + iconTextGap

    @ViewBuilder
    private func projectRows(
        _ section: CodeSidebarVisibleProjectSection,
        sectionIndex: Int,
        sectionCount: Int,
        hasPrecedingSection: Bool,
        previousProjectId: String?,
        nextProjectId: String?,
        canReorder: Bool,
        activeInsertionIndex: Int?,
        snippets: [String: String]
    ) -> some View {
        let project = section.project
        let hasThreads = !section.items.isEmpty
        let isBeingDragged = draggingProjectId == project.id
        let showTopInsertionLine = activeInsertionIndex == sectionIndex
        let showBottomInsertionLine = sectionIndex == sectionCount - 1 && activeInsertionIndex == sectionCount
        let headerMidpointY = section.topPadding + Self.folderRowHeight * 0.5
        let topLineOffsetY = section.topPadding > 2 ? (section.topPadding - 5) * 0.5 : -1

        if CodeSidebarProjectSpacing.showsSectionDividerBeforeProject(
            isFirstVisible: sectionIndex == 0,
            hasPrecedingSection: hasPrecedingSection,
            previousProjectExpanded: section.previousProjectExpanded,
            isTouchPlatform: Self.isTouchPlatform
        ) {
            sectionDividerRow(top: sectionIndex == 0 ? 6 : 8, bottom: 4)
        }

        projectHeader(
            project,
            sectionIndex: sectionIndex,
            sectionCount: sectionCount,
            previousProjectId: previousProjectId,
            nextProjectId: nextProjectId,
            expanded: section.expanded,
            hasThreads: hasThreads,
            threadCount: section.items.count,
            summary: section.summary,
            canReorder: canReorder,
            isBeingDragged: isBeingDragged
        )
        .sidebarListRow(
            top: section.topPadding,
            bottom: Self.isTouchPlatform && section.expanded && hasThreads ? 0 : 1
        )
        .overlay(alignment: .top) {
            if showTopInsertionLine {
                folderDropInsertionLine
                    .offset(y: topLineOffsetY)
            }
        }
        .overlay(alignment: .bottom) {
            if showBottomInsertionLine && !section.expanded {
                folderDropInsertionLine
                    .offset(y: 2)
            }
        }
        .onDrop(
            of: ProjectFolderDropDelegate.acceptedTypes,
            delegate: makeFolderDropDelegate(
                ownerId: "\(project.id):header",
                sectionIndex: sectionIndex,
                headerMidpointY: headerMidpointY
            )
        )

        if section.expanded {
            if section.items.isEmpty {
                Text(L("No Threads"))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary)
                    // In line with the threads' titles and the project's name.
                    .padding(.leading, Self.projectTextInset)
                    .padding(.vertical, 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(isBeingDragged ? 0.35 : 1)
                    .sidebarListRow(leading: 8)
                    .overlay(alignment: .bottom) {
                        if showBottomInsertionLine {
                            folderDropInsertionLine
                                .offset(y: 2)
                        }
                    }
                    .onDrop(
                        of: ProjectFolderDropDelegate.acceptedTypes,
                        delegate: makeFolderDropDelegate(
                            ownerId: "\(project.id):empty",
                            sectionIndex: sectionIndex,
                            headerMidpointY: nil
                        )
                    )
                    .sidebarRowTransition(reduceMotion: reduceMotion)
            } else {
                let lastItemId = section.items.last?.id
                ForEach(Array(section.items.enumerated()), id: \.element.id) { index, entry in
                    let snippet = threadSearchSnippet(for: entry.thread, snippets: snippets)
                    let spacing = threadRowSpacing(
                        at: index,
                        in: section.items,
                        hasSubtitle: !(snippet ?? "").isEmpty
                    )
                    let isTransitioning = transitioningWorkingThreadId == entry.id
                    let isSelectedForWorking = isTransitioning && state.selectedCodeThreadId == entry.id
                    threadRow(
                        entry,
                        searchSnippet: snippet,
                        rowVerticalPadding: CGFloat(spacing.verticalPadding),
                        inPinnedSection: false,
                        projectName: nil
                    )
                        .opacity(isBeingDragged ? 0.35 : 1)
                        .sidebarListRow(leading: 8, top: CGFloat(spacing.topInset), bottom: CGFloat(spacing.bottomInset))
                        .overlay(alignment: .bottom) {
                            if showBottomInsertionLine && entry.id == lastItemId {
                                folderDropInsertionLine
                                    .offset(y: 2)
                            }
                        }
                        .onDrop(
                            of: ProjectFolderDropDelegate.acceptedTypes,
                            delegate: makeFolderDropDelegate(
                                ownerId: "\(project.id):thread:\(entry.id)",
                                sectionIndex: sectionIndex,
                                headerMidpointY: nil
                            )
                        )
                        .workingSessionSource(
                            entry.id,
                            selected: isSelectedForWorking,
                            isTransitioning: isTransitioning,
                            reduceMotion: reduceMotion,
                            in: workingMotion
                        )
                }
            }
        }
    }

    private func makeFolderDropDelegate(
        ownerId: String,
        sectionIndex: Int,
        headerMidpointY: CGFloat?
    ) -> ProjectFolderDropDelegate {
        ProjectFolderDropDelegate(
            ownerId: ownerId,
            sectionIndex: sectionIndex,
            headerMidpointY: headerMidpointY,
            context: folderDragContext,
            draggingProjectId: $draggingProjectId,
            dropState: $folderDropState
        )
    }

    private var folderDropInsertionLine: some View {
        HStack(spacing: 0) {
            Circle()
                .fill(AnymorphColor.fgPrimary)
                .frame(width: 5, height: 5)
            Rectangle()
                .fill(AnymorphColor.fgPrimary)
                .frame(height: 1.5)
        }
        .padding(.leading, Self.iconColumnLeading + 6)
        .padding(.trailing, 10)
        .allowsHitTesting(false)
    }

    private func folderIcon(for project: CodeProject, iconState: CodeProjectFolderIconState, size: CGFloat = 15) -> some View {
        CodeProjectIconView(
            appearance: state.codeProjectAppearance(for: project),
            folderState: iconState,
            size: size
        )
        .equatable()
    }

    private func folderAccessibilityValue(expanded: Bool, hasThreads: Bool) -> String {
        if expanded { return L("Expanded") }
        return hasThreads ? L("Collapsed") : "\(L("Collapsed")), \(L("No Threads"))"
    }

    private func folderDragPreview(project: CodeProject, hasThreads: Bool, threadCount: Int) -> some View {
        HStack(spacing: 6) {
            folderIcon(for: project, iconState: hasThreads ? .closedWithThreads : .closedEmpty, size: 14)
            Text(project.name)
                .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                .lineLimit(1)
            if threadCount > 0 {
                Text("\(threadCount)")
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                .fill(AnymorphColor.menuSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                        .strokeBorder(AnymorphColor.menuStroke, lineWidth: 1)
                )
        )
    }

    private func clearStaleFolderDragIfMouseReleased() {
        guard draggingProjectId != nil || folderDropState != nil else { return }
        if NSEvent.pressedMouseButtons & 1 == 0 {
            draggingProjectId = nil
            folderDropState = nil
        }
    }

    /// A project's folding row: one folder that opens with the project (in the icon column threads leave empty), its
    /// name in a quieter style than its threads', a live folder update indicator, drag-and-drop reordering, and a
    /// hover new-thread button.
    private func projectHeader(
        _ project: CodeProject,
        sectionIndex: Int,
        sectionCount: Int,
        previousProjectId: String?,
        nextProjectId: String?,
        expanded: Bool,
        hasThreads: Bool,
        threadCount: Int,
        summary: CodeProjectFolderSummary,
        canReorder: Bool,
        isBeingDragged: Bool
    ) -> some View {
        let headerStatus = summary.headerStatus(isExpanded: expanded)
        let headerCount = summary.headerCount(isExpanded: expanded)
        let iconState = CodeProjectFolderIconState.resolve(isExpanded: expanded, hasThreads: hasThreads)
        let isTouchPlatform = Self.isTouchPlatform
        let metrics = Self.actionMetrics
        func toggleFolder() {
            withAnimation(AnymorphMotion.fast) {
                if !hasThreads {
                    if expanded { openedEmptyFolders.remove(project.id) }
                    else { openedEmptyFolders.insert(project.id) }
                    return
                }
                state.toggleCodeProjectCollapsed(project.id)
            }
        }
        return CodeSidebarHoverReader { isPointerHovered in
            let chrome = CodeProjectHeaderChrome.resolve(
                isPointerHovered: isPointerHovered,
                isTouchPlatform: isTouchPlatform,
                isDraggingAnyProject: draggingProjectId != nil
            )
            HStack(spacing: 6) {
                HStack(spacing: 0) {
                    folderIcon(for: project, iconState: iconState)
                        .frame(width: Self.iconColumnWidth)
                        .padding(.trailing, Self.iconTextGap)
                        .accessibilityHidden(true)
                    Text(project.name)
                        .anymorphText(
                            .footnote,
                            weight: .emphasis,
                            color: AnymorphColor.fgSecondary
                        )
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let headerStatus {
                        folderStatusIndicator(
                            status: headerStatus,
                            count: headerCount
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(perform: toggleFolder)
                .modifier(
                    FolderDragModifier(
                        enabled: canReorder,
                        payload: {
                            draggingProjectId = project.id
                            return NSItemProvider(object: "\(ProjectFolderDropDelegate.payloadPrefix)\(project.id)" as NSString)
                        },
                        preview: {
                            folderDragPreview(project: project, hasThreads: hasThreads, threadCount: threadCount)
                        }
                    )
                )
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityValue(folderAccessibilityValue(expanded: expanded, hasThreads: hasThreads))
                .accessibilityAction { toggleFolder() }

                // Kept in the layout while hidden so the status indicator never shifts; it is also in the context menu.
                CodeProjectNewThreadButton(
                    projectName: project.name,
                    metrics: metrics,
                    action: { startThread(in: project) }
                )
                .opacity(chrome.showsNewThreadButton ? 1 : 0)
                .allowsHitTesting(chrome.showsNewThreadButton)
            }
            .padding(.leading, Self.iconColumnLeading)
            .padding(.trailing, CGFloat(metrics.projectHeaderTrailingInset))
            .frame(height: Self.folderRowHeight)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                    .fill(chrome.showsHoverBackground ? AnymorphColor.sidebarHover : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .opacity(isBeingDragged ? 0.35 : 1)
        .popover(
            isPresented: Binding(
                get: { projectEditingIconId == project.id },
                set: { isPresented in
                    if !isPresented && projectEditingIconId == project.id {
                        projectEditingIconId = nil
                    }
                }
            ),
            arrowEdge: .trailing
        ) {
            CodeProjectIconPickerPopover(state: state, project: project)
        }
        .contextMenu {
            Button {
                startThread(in: project)
            } label: {
                Label(L("New Thread"), systemImage: "square.and.pencil")
            }
            .keyboardShortcut("n", modifiers: .command)
            Button {
                projectEditingIconId = project.id
            } label: {
                Label(L("Change Icon…"), systemImage: "paintbrush")
            }
            if sectionCount > 1 && canReorder {
                Divider()
                if sectionIndex > 0, let prevId = previousProjectId {
                    Button {
                        withAnimation(AnymorphMotion.fast) {
                            state.reorderCodeProject(moving: project.id, to: prevId)
                        }
                    } label: {
                        Label(L("Move Up__v2"), systemImage: "arrow.up")
                    }
                }
                if sectionIndex + 1 < sectionCount, let nextId = nextProjectId {
                    Button {
                        withAnimation(AnymorphMotion.fast) {
                            state.reorderCodeProject(moving: project.id, to: nextId)
                        }
                    } label: {
                        Label(L("Move Down__v2"), systemImage: "arrow.down")
                    }
                }
            }
            Divider()
            Button(role: .destructive) {
                projectPendingDelete = project
            } label: {
                Label(L("Delete Project"), systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func folderStatusIndicator(status: CodeThreadVisualStatus, count: Int) -> some View {
        HStack(spacing: 4) {
            if status == .running {
                MorphAntigravityDots(dotSize: 2.2, spacing: 1.8)
                    .frame(width: 12, height: 12)
            } else {
                MorphCodeStatusDot(status, size: 7)
            }
            if count > 1 {
                Text("\(count)")
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary, tabular: true)
            }
        }
        .accessibilityLabel(folderStatusAccessibilityLabel(status: status, count: count))
    }

    private func folderStatusAccessibilityLabel(status: CodeThreadVisualStatus, count: Int) -> String {
        let kind: String
        switch status {
        case .awaitingAction: kind = L("Needs Attention")
        case .failed: kind = L("Failed__v2")
        case .completedUnread: kind = L("Completed__v2")
        case .running: kind = L("Running")
        case .idle: kind = ""
        }
        return count > 1 ? L("sidebar.triageCount", kind, count) : kind
    }

    private func startThread(in project: CodeProject) {
        state.startNewCodeThread(projectId: project.id)
        onOpen()
    }

    private func threadSearchSnippet(for thread: CodeThread, snippets: [String: String]) -> String? {
        trimmedQuery.isEmpty || thread.title.lowercased().contains(trimmedQuery)
            ? nil
            : snippets[thread.id]
    }

    private func nearestRootProjectId(before index: Int, in entries: [CodeThreadListEntry]) -> String? {
        guard index > 0, entries[index].depth > 0 else { return nil }
        for cursor in stride(from: index - 1, through: 0, by: -1) {
            if entries[cursor].depth == 0 {
                return entries[cursor].thread.projectId
            }
        }
        return nil
    }

    private func threadRowSpacing(
        at index: Int,
        in entries: [CodeThreadListEntry],
        hasSubtitle: Bool
    ) -> CodeSidebarThreadRowSpacing {
        let entry = entries[index]
        let followedByNested = index + 1 < entries.count && entries[index + 1].depth > 0
        return CodeSidebarProjectSpacing.threadRowSpacing(
            isTouchPlatform: Self.isTouchPlatform,
            hasSubtitle: hasSubtitle,
            isNested: entry.depth > 0,
            followedByNested: followedByNested
        )
    }

    /// A thread's row. Always a single clean line inside project folders (status reads from the colored dot or
    /// 4-dot spinner, with full status detail in the tooltip and VoiceOver). Shows a second line only for the
    /// project name inside 고정됨 or a matched message snippet while searching.
    private func threadRow(
        _ entry: CodeThreadListEntry,
        searchSnippet: String?,
        rowVerticalPadding: CGFloat,
        inPinnedSection: Bool,
        projectName: String?
    ) -> some View {
        let thread = entry.thread
        return CodeSidebarThreadRowScope(
            state: state,
            entry: entry,
            inPinnedSection: inPinnedSection,
            projectName: projectName,
            searchSnippet: searchSnippet,
            rowVerticalPadding: rowVerticalPadding,
            onOpen: onOpen,
            onArchive: { archive(thread) }
        )
    }

    private func archive(_ thread: CodeThread) {
        Task { await state.archiveCodeThread(id: thread.id, archived: !thread.isEffectivelyArchived) }
    }

    private func openArchivedThread() {
        guard let thread = archivedThreadToOpen else { return }
        archivedThreadToOpen = nil
        state.prepareSelectCodeThread(thread)
        onOpen()
        Task { await state.selectCodeThread(thread, alreadyPrepared: true) }
    }

    /// Snoozed shelf, Scheduled entry, and the local Settings & Daemon menu footer.
    private func footer(scheduledRunThreads: [CodeThread]) -> some View {
        VStack(spacing: 2) {
            AnymorphDivider()
                .padding(.bottom, 4)

            CodeSnoozedShelf(state: state, onOpen: onOpen)
            scheduledEntry(scheduledRunThreads: scheduledRunThreads)

            Menu {
                MorphMenuItem(L("Settings"), icon: .symbol("gearshape"), trailing: "⌘,") {
                    state.openSettings(.general)
                }
                MorphMenuItem(
                    L("Archive"),
                    icon: .symbol("archivebox"),
                    trailing: archiveMenuBadgeCount > 0 ? "\(archiveMenuBadgeCount)" : nil
                ) {
                    state.isCodeArchivePresented = true
                }
                MorphMenuDivider()
                MorphMenuItem(L("Providers & Keys"), icon: .symbol("key")) {
                    state.openSettings(.providers)
                }
                MorphMenuItem(L("Harness & MCP"), icon: .symbol("wrench.and.screwdriver")) {
                    state.openSettings(.harness)
                }
                MorphMenuItem(L("Skills"), icon: .symbol("book.closed")) {
                    state.openSettings(.skills)
                }
                MorphMenuItem(L("Memory"), icon: .symbol("brain.head.profile")) {
                    state.openSettings(.memory)
                }
                MorphMenuItem(L("Archived Threads"), icon: .symbol("archivebox")) {
                    state.openSettings(.archivedSessions)
                }
                MorphMenuDivider()
                MorphMenuItem(L("Refresh"), icon: .symbol("arrow.triangle.2.circlepath"), trailing: "⌘R") {
                    Task { await state.syncNow(userInitiated: true) }
                }
                MorphMenuSubmenu(L("Theme"), value: state.themeMode.label, width: 180, id: "theme-mode") {
                    ForEach(MorphThemeMode.allCases) { mode in
                        MorphMenuItem(mode.label, isSelected: state.themeMode == mode, id: "theme-\(mode.rawValue)") {
                            state.themeMode = mode
                        }
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                        .frame(width: 24, height: 24)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L("Settings & Daemon"))
                            .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                            .lineLimit(1)
                        Text(state.localBridgeOnline ? L("%@ · Online", MacBridgeAgent.activeListenAddress) : L("Local daemon offline"))
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Circle()
                        .fill(state.localBridgeOnline ? AnymorphColor.statusDone : AnymorphColor.fgQuaternary)
                        .frame(width: 6, height: 6)
                }
                .padding(.horizontal, 8)
                .frame(height: 40)
                .modifier(MorphComposerHoverPlate(cornerRadius: AnymorphRadius.lg))
            }
            .morphNativeMenuButton(name: "code-settings")
            .accessibilityLabel(L("Settings and local daemon"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
    }
}

/// Hands its content whether a pointer is currently over it, without re-evaluating the whole sidebar list.
/// Touch-only devices never fire `.onHover`, so pointer hover stays `false` at rest while still supporting indirect
/// pointers (macOS and iPadOS trackpad/mouse).
private struct CodeSidebarHoverReader<Content: View>: View {
    @ViewBuilder let content: (Bool) -> Content
    @State private var hovered = false

    var body: some View {
        content(hovered)
            .onHover { isInside in
                if hovered != isInside {
                    hovered = isInside
                }
            }
    }
}

/// Isolates per-row selection and working-source observation for Review rows so thread switching
/// never invalidates `MorphCodeSidebarView.threadList`.
private struct CodeSidebarReviewRowScope: View {
    @Bindable var state: MorphAppState
    let thread: CodeThread
    let subtitle: String?
    let projectAppearance: CodeProjectAppearance?
    let onOpen: () -> Void
    @State private var isHovered = false

    var body: some View {
        let box = state.codeThreadBox(for: thread.id)
        let run = box.liveRun
        let hasPendingApproval = run?.approval != nil || box.approvals.contains { $0.status == "pending" }
        let hasPendingQuestion = run?.question != nil || !box.pendingQuestions.isEmpty
        let visualStatus = thread.visualStatus(signals: CodeThreadSignals(
            isRunning: box.hasLiveRun,
            hasPendingApproval: hasPendingApproval,
            hasPendingQuestion: hasPendingQuestion
        ))
        let isThreadSelected = box.isSelected
        let isSelected = state.codeDestination == .threads && isThreadSelected
        MorphSidebarRow(
            thread.title,
            threadId: thread.id,
            subtitle: subtitle,
            meta: thread.reviewRequestedAt.map { MorphPalette.listTimeLabel($0) },
            isSelected: isSelected,
            externalHover: isHovered,
            verticalPadding: CGFloat(CodeSidebarProjectSpacing.threadRowVerticalPadding(isTouchPlatform: false, hasSubtitle: !(subtitle ?? "").isEmpty)),
            leadingAlignment: .top,
            titleWeight: .base,
            compactSubtitle: false,
            action: {
                state.prepareSelectCodeThread(thread)
                onOpen()
                Task { await state.selectCodeThread(thread, alreadyPrepared: true) }
            },
            leading: {
                Group {
                    if visualStatus == .running {
                        CodeThreadRow.spinner
                    } else if visualStatus.needsAttention {
                        CodeThreadRow.statusDot(visualStatus)
                    } else {
                        Image(systemName: thread.parsedReviewReason == .snoozeExpired ? "sun.max" : "clock.arrow.circlepath")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AnymorphColor.fgSecondary)
                    }
                }
                .codeSidebarTitleLineSlot()
            },
            trailing: { EmptyView() },
            subtitleLeading: {
                if let projectAppearance {
                    CodeProjectIconView(appearance: projectAppearance, size: 12)
                        .equatable()
                }
            }
        )
        .onHover { isInside in
            if isHovered != isInside {
                isHovered = isInside
            }
            if isInside {
                state.prewarmCodeThreadOnHover(thread.id)
            }
        }
        .contextMenu {
            CodeSnoozeNativeMenu(state: state, thread: thread)
            Divider()
            Button {
                Task { await state.archiveCodeThread(id: thread.id, archived: true) }
            } label: {
                Label(L("Archive__v2"), systemImage: "archivebox")
            }
        }
    }
}

/// Isolates per-row selection and live-run observation via `CodeThreadBox` so thread switching
/// and background prefetching only redraw the 1-2 affected rows instead of all N sidebar rows.
private struct CodeSidebarThreadRowScope: View {
    @Bindable var state: MorphAppState
    let entry: CodeThreadListEntry
    let inPinnedSection: Bool
    let projectName: String?
    let searchSnippet: String?
    let rowVerticalPadding: CGFloat
    let onOpen: () -> Void
    let onArchive: () -> Void

    var body: some View {
        let thread = entry.thread
        let box = state.codeThreadBox(for: thread.id)
        let run = box.liveRun
        let isLocal = box.isLocal
        let target = thread.executionTarget.running(onLocalBridge: isLocal)
        let isThreadSelected = box.isSelected
        let hasPendingApproval = run?.approval != nil || box.approvals.contains { $0.status == "pending" }
        let hasPendingQuestion = run?.question != nil || !box.pendingQuestions.isEmpty
        let visualStatus = thread.visualStatus(signals: CodeThreadSignals(
            isRunning: box.hasLiveRun,
            hasPendingApproval: hasPendingApproval,
            hasPendingQuestion: hasPendingQuestion
        ))
        let modelOptions = state.cachedLocalCodeModels
        let detailParts = [
            CodeModelOption.displayName(for: thread.model, dynamic: modelOptions),
            thread.branch,
            state.codeTargetLabel(target),
            MorphPalette.listTimeLabel(thread.updatedAt),
        ].compactMap { $0 }.filter { !$0.isEmpty }

        CodeThreadRow(
            thread: thread,
            run: run,
            visualStatus: visualStatus,
            hasPendingQuestion: hasPendingQuestion,
            isSnoozed: box.isSnoozed,
            detailParts: detailParts,
            isSelected: state.codeDestination == .threads && isThreadSelected,
            showsPin: CodeSidebarPinnedRowPolicy.showsTrailingPinMark(
                isTouchPlatform: false,
                inPinnedSection: inPinnedSection,
                isPinned: thread.isPinned
            ),
            inPinnedSection: inPinnedSection,
            isNested: entry.depth > 0,
            reservesIconColumn: !inPinnedSection,
            verticalPadding: rowVerticalPadding,
            projectName: inPinnedSection ? projectName : nil,
            projectAppearance: (inPinnedSection && projectName != nil)
                ? state.codeProjectAppearance(forProjectId: thread.projectId)
                : nil,
            searchSnippet: searchSnippet,
            state: state,
            onArchive: onArchive
        ) {
            // Prepare selection & hydrate cached messages from warm buffer before onOpen() to eliminate blank flashes.
            state.prepareSelectCodeThread(thread)
            onOpen()
            Task { await state.selectCodeThread(thread, alreadyPrepared: true) }
        }
        .padding(.leading, CGFloat(CodeSidebarProjectSpacing.nestedRowLeadingIndent(depth: entry.depth, isTouchPlatform: false)))
        .contextMenu {
            MorphCodeThreadMenuItems(state: state, thread: thread, isRunning: box.hasLiveRun)
        }
    }
}

/// A thread in the sidebar by its title, under a project row that shows where its threads run.
/// Keeps rows single-line with semantic status dots (amber = awaiting action, red = failed unread, green = completed
/// unread) or the darker 2×2 animated dot matrix (`MorphAntigravityDots`) while running; status words live in tooltips
/// and accessibility labels rather than bloating row height.
private struct CodeThreadRow: View {
    let thread: CodeThread
    /// The thread's running turn. Activity text is only queried on demand while hovered so idle running rows never
    /// subscribe to 30Hz tool-step updates.
    let run: CodeLiveRun?
    let visualStatus: CodeThreadVisualStatus
    let hasPendingQuestion: Bool
    let isSnoozed: Bool
    /// What the tooltip lists after the status: model, branch, where it runs and when it last changed.
    let detailParts: [String]
    let isSelected: Bool
    /// A pin before the trailing marks, on a pinned thread in the 고정됨 section.
    var showsPin: Bool = false
    /// Whether the row is displayed inside the top Pinned section.
    var inPinnedSection: Bool = false
    /// An arrow before the title, for a delegated thread listed under the thread it was delegated from.
    var isNested: Bool = false
    /// Keeps an empty 18pt icon column before the title, so a thread under a project starts on the project name's line.
    /// A nested thread's arrow sits in that column.
    var reservesIconColumn: Bool = false
    /// Vertical padding passed to `MorphSidebarRow`.
    var verticalPadding: CGFloat = 6
    /// Project name shown in subtitle when the row lives in the top 고정됨 section.
    var projectName: String? = nil
    /// Project icon shown beside `projectName` on the subtitle line when present.
    var projectAppearance: CodeProjectAppearance? = nil
    /// The matching text from the thread's messages while the sidebar search found it there.
    var searchSnippet: String? = nil
    /// For the hover snooze button's menu.
    let state: MorphAppState
    let onArchive: () -> Void
    let action: () -> Void
    @State private var isHovered = false
    /// Keeps the hover buttons while the snooze menu is open and the pointer is over it, off the row.
    @State private var isSnoozeMenuOpen = false

    private var subtitle: String? {
        let parts = [projectName, searchSnippet].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The status the tooltip and VoiceOver read. Reads `run.currentActivity` only when hovered so unhovered
    /// running rows never subscribe to high-frequency live activity changes.
    private func statusDescription(includeLiveActivity: Bool) -> String? {
        if let run {
            if run.isCancelling { return L("Stopping") }
            if hasPendingQuestion { return L("Waiting for Reply") }
            if run.approval != nil || visualStatus == .awaitingAction {
                return L("Approval required")
            }
            let queueCount = thread.queue?.count ?? 0
            let base: String
            if includeLiveActivity {
                let activity = run.currentActivity.trimmingCharacters(in: .whitespacesAndNewlines)
                base = activity.isEmpty ? L("Working") : activity
            } else {
                base = L("Working")
            }
            return queueCount > 0 ? L("%1$@ · %2$@ queued", base, queueCount) : base
        }
        switch visualStatus {
        case .awaitingAction:
            if hasPendingQuestion { return L("Waiting for Reply") }
            return L("Approval required")
        case .failed:
            return L("Failed__v2")
        case .completedUnread:
            return L("Completed__v2")
        case .running:
            return L("Working")
        case .idle:
            return thread.status == "error" ? L("Last Run Failed") : nil
        }
    }

    var body: some View {
        let isRunning = run != nil
        let status = statusDescription(includeLiveActivity: isHovered)
        // A thread waiting on an approval keeps its amber dot instead of offering Snooze: hiding it would leave
        // the turn stalled out of sight. One waiting on a reply can be snoozed, as a way to answer later.
        let awaitsApproval = visualStatus == .awaitingAction && !hasPendingQuestion
        let trailingAccessory = CodeThreadTrailingAccessory.resolve(
            visualStatus: visualStatus,
            isRunning: isRunning,
            isHovered: isHovered,
            allowsQuickArchive: true,
            allowsQuickSnooze: !awaitsApproval,
            keepsQuickActions: isSnoozeMenuOpen
        )
        let rowExternalHover: Bool? = isHovered || isSnoozeMenuOpen
        let hierarchy = CodeSidebarThreadRowHierarchy.resolve(
            isTouchPlatform: false,
            isNested: isNested,
            inPinnedSection: inPinnedSection,
            needsAttention: visualStatus.needsAttention
        )
        MorphSidebarRow(
            thread.title,
            threadId: thread.id,
            subtitle: subtitle,
            meta: nil,
            isSelected: isSelected,
            externalHover: rowExternalHover,
            verticalPadding: verticalPadding,
            leadingAlignment: .top,
            leadingSpacing: 10,
            titleScale: .callout,
            titleWeight: hierarchy.emphasizesTitle ? .emphasis : .base,
            titleColor: hierarchy.isSubordinate ? AnymorphColor.fgSecondary : AnymorphColor.fgPrimary,
            compactSubtitle: false,
            action: action,
            leading: {
                if reservesIconColumn {
                    // An empty column as tall as the title's line, so it never makes a one-line row taller and a
                    // delegated thread's arrow stays on the title when a preview line follows.
                    Color.clear
                        .codeSidebarTitleLineSlot()
                        .overlay {
                            if isNested {
                                Self.nestedArrow
                            }
                        }
                } else if isNested {
                    Self.nestedArrow
                        .codeSidebarTitleLineSlot(width: nil)
                }
            },
            trailing: {
                if let pr = thread.primaryLinkedPR {
                    CodeLinkedPRBadge(pr: pr, compact: true)
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
                }
                if isSnoozed {
                    Image(systemName: "moon.zzz")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
                        .accessibilityLabel(L("Snoozed__v2"))
                }
                if showsPin {
                    Self.pinMark
                }
                switch trailingAccessory {
                case .quickActions(let snooze, let archive):
                    if snooze {
                        CodeThreadQuickSnoozeButton(state: state, thread: thread, isMenuOpen: $isSnoozeMenuOpen)
                    }
                    if archive {
                        quickArchiveButton(action: onArchive)
                    }
                case .statusDot(let status):
                    Self.statusDot(status)
                case .spinner:
                    Self.spinner
                case .connecting, .syncing, .none:
                    EmptyView()
                }
            },
            subtitleLeading: {
                if let projectAppearance, let projectName, !projectName.isEmpty {
                    CodeProjectIconView(appearance: projectAppearance, size: 12)
                        .equatable()
                }
            }
        )
        .accessibilityValue(status ?? "")
        .help(([status].compactMap { $0 } + detailParts).joined(separator: " · "))
        .onHover { isInside in
            if isHovered != isInside {
                isHovered = isInside
            }
            if isInside {
                state.prewarmCodeThreadOnHover(thread.id)
            }
        }
    }

    /// Hover-only quick archive button, after the quick snooze button, kept inside a 12pt-tall layout slot so showing it never grows the
    /// single-line row height or shifts sibling rows, while its overlay keeps a generous 20×20pt hit target.
    private func quickArchiveButton(action: @escaping () -> Void) -> some View {
        Color.clear
            .frame(width: 14, height: 12)
            .overlay {
                QuickArchiveButton(action: action)
                    .help(isSelected ? L("Archive (⌘E)") : L("Archive__v2"))
            }
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
    }

    private struct QuickArchiveButton: View {
        let action: () -> Void
        @State private var hovered = false

        var body: some View {
            Button(action: action) {
                Image(systemName: "archivebox")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(hovered ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                    .frame(width: 20, height: 20)
                    .background(
                        RoundedRectangle(cornerRadius: AnymorphRadius.xs, style: .continuous)
                            .fill(hovered ? AnymorphColor.sidebarSelected : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
            .onHover { hovered = $0 }
            .accessibilityLabel(L("Archive__v2"))
        }
    }

    /// The pin on the title's line of a pinned thread.
    static var pinMark: some View {
        Image(systemName: "pin.fill")
            .symbolRenderingMode(.monochrome)
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(AnymorphColor.fgTertiary)
            .rotationEffect(.degrees(45))
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
            .accessibilityLabel(L("Pinned"))
    }

    /// The arrow before a delegated thread listed under the thread it was delegated from.
    static var nestedArrow: some View {
        Image(systemName: "arrow.turn.down.right")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(AnymorphColor.fgQuaternary)
    }

    /// Antigravity-style 2×2 pulsing dot matrix on the title's line while a turn runs.
    static var spinner: some View {
        MorphAntigravityDots(dotSize: 2.5, spacing: 2.2)
            .frame(width: 14, height: 14)
            // Centers it on the title's capitals, which stand about 9 points above the line it shares.
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
    }

    /// Semantic status dot on the title's line (amber = awaiting action, red = failed, green = completed).
    static func statusDot(_ status: CodeThreadVisualStatus) -> some View {
        MorphCodeStatusDot(status, size: 7)
            .frame(width: 14, height: 14)
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
    }
}

/// Quick new-thread button on a project folder row, with pointer hover feedback on macOS/iPad and a full touch target on iOS.
private struct CodeProjectNewThreadButton: View {
    let projectName: String
    let metrics: CodeSidebarActionMetrics
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: metrics.projectComposeSymbol)
                .font(.system(size: CGFloat(metrics.projectComposeIconSize), weight: .regular))
                .foregroundStyle(hovered ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                .frame(width: CGFloat(metrics.projectComposeButtonSize), height: CGFloat(metrics.projectComposeButtonSize))
                .background(
                    RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                        .fill(hovered ? AnymorphColor.sidebarSelected : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous))
        }
        .buttonStyle(.morphPlain)
        .onHover { hovered = $0 }
        .help(L("New thread in %@", projectName))
        .accessibilityLabel(L("New thread in %@", projectName))
    }
}


/// One visible project folder section inside `MorphCodeSidebarView`.
private struct CodeSidebarVisibleProjectSection: Identifiable {
    let project: CodeProject
    let summary: CodeProjectFolderSummary
    let items: [CodeThreadListEntry]
    let expanded: Bool
    let previousProjectExpanded: Bool
    let topPadding: CGFloat

    var id: String { project.id }
}

/// Memoizes `MorphCodeSidebarView.threadList` triage grouping and project summaries so unrelated state updates
/// (folder drag state, popovers, animations) never re-run `nestedByTriage` or `CodeProjectFolderSummary.summarize`.
@MainActor
private final class CodeSidebarGroupingCache {
    struct Snapshot {
        let snippets: [String: String]
        let pinned: [CodeThreadListEntry]
        let archivedSearchMatches: Int
        let workingThreads: [CodeThread]
        let workingOrderIds: [String]
        let workingIds: Set<String>
        let visibleProjectSections: [CodeSidebarVisibleProjectSection]
        let orderedProjectIds: [String]
        let activeProjectKeys: Set<String>
    }

    private struct Key: Equatable {
        let catalog: CodeCatalogIndex
        let projects: [CodeProject]
        let listedThreadsCount: Int
        let archivedThreadsCount: Int
        let reviewThreadIds: [String]
        let scheduledRunIds: Set<String>
        let listedUnder: [String: String]
        let trimmedQuery: String
        let searchHits: [CodeSearchHit]
        let collapsedProjectIds: Set<String>
        let openedEmptyFolders: Set<String>
        let stickyTriageThreadId: String?
        let stickyTriageStatus: CodeThreadVisualStatus?
        let snoozeClockTick: Int
        let workingOrder: [String]
    }

    private var lastKey: Key?
    private var lastListedThreads: [CodeThread] = []
    private var lastArchivedThreads: [CodeThread] = []
    private var cachedSnapshot: Snapshot?

    private static func arraysShareBuffer<T>(_ lhs: [T], _ rhs: [T]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        if lhs.isEmpty { return true }
        let lPtr = lhs.withUnsafeBufferPointer(\.baseAddress)
        let rPtr = rhs.withUnsafeBufferPointer(\.baseAddress)
        return lPtr != nil && lPtr == rPtr
    }

    func resolve(
        catalog: CodeCatalogIndex,
        projects: [CodeProject],
        listedThreads: [CodeThread],
        archivedThreads: [CodeThread],
        reviewThreads: [CodeThread],
        scheduledRunIds: Set<String>,
        listedUnder: [String: String],
        trimmedQuery: String,
        searchHits: [CodeSearchHit],
        collapsedProjectIds: Set<String>,
        openedEmptyFolders: Set<String>,
        stickyTriageThreadId: String?,
        stickyTriageStatus: CodeThreadVisualStatus?,
        snoozeClockTick: Int,
        workingOrder: [String],
        isWorking: (CodeThread) -> Bool
    ) -> Snapshot {
        let key = Key(
            catalog: catalog,
            projects: projects,
            listedThreadsCount: listedThreads.count,
            archivedThreadsCount: archivedThreads.count,
            reviewThreadIds: reviewThreads.map(\.id),
            scheduledRunIds: scheduledRunIds,
            listedUnder: listedUnder,
            trimmedQuery: trimmedQuery,
            searchHits: searchHits,
            collapsedProjectIds: collapsedProjectIds,
            openedEmptyFolders: openedEmptyFolders,
            stickyTriageThreadId: stickyTriageThreadId,
            stickyTriageStatus: stickyTriageStatus,
            snoozeClockTick: snoozeClockTick,
            workingOrder: workingOrder
        )

        if let cachedSnapshot,
           lastKey == key,
           (Self.arraysShareBuffer(lastListedThreads, listedThreads) || lastListedThreads == listedThreads),
           (Self.arraysShareBuffer(lastArchivedThreads, archivedThreads) || lastArchivedThreads == archivedThreads) {
            return cachedSnapshot
        }

        let now = Date()
        let activeSchedules = catalog.activeScheduleIds
        let isSearching = !trimmedQuery.isEmpty

        var snippets: [String: String] = [:]
        if isSearching {
            for hit in searchHits where hit.kind == "message" && snippets[hit.threadId] == nil {
                let clean = hit.snippet
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    snippets[hit.threadId] = clean
                }
            }
        }

        let catalogMatchedIds: Set<String> = isSearching
            ? Set(catalog.search(query: trimmedQuery, includeArchived: true, limit: 1_000).map(\.thread.id))
            : []
        let reviewIds = Set(reviewThreads.map(\.id))
        let pinnedSection = catalog.pinnedThreadIds
        let signals: (CodeThread) -> CodeThreadSignals = { catalog.signals(for: $0.id) }

        let pinnedHiddenIds = scheduledRunIds.union(reviewIds)
        let pinned: [CodeThreadListEntry]
        if pinnedSection.isEmpty {
            pinned = []
        } else {
            let basePinned = listedThreads.filter {
                pinnedSection.contains($0.id)
                    && !pinnedHiddenIds.contains($0.id)
                    && (isSearching || $0.isActiveForTriage(now: now, activeScheduleIds: activeSchedules))
            }
            let matchedPinned = isSearching
                ? basePinned.filter { catalogMatchedIds.contains($0.id) || snippets[$0.id] != nil }
                : basePinned
            pinned = CodeThread.nestedByTriage(
                matchedPinned,
                signals: signals,
                stickyThreadId: stickyTriageThreadId,
                stickyStatus: stickyTriageStatus
            )
        }

        let archivedSearchMatches: Int = isSearching
            ? archivedThreads.reduce(into: 0) { count, thread in
                if catalogMatchedIds.contains(thread.id) || snippets[thread.id] != nil {
                    count += 1
                }
            }
            : 0

        let hiddenFromProjects = scheduledRunIds.union(pinnedSection).union(reviewIds)
        let workingCandidates = isSearching
            ? []
            : listedThreads.filter { !hiddenFromProjects.contains($0.id) && listedUnder[$0.projectId] != nil && isWorking($0) }
        let workingThreads = CodeSidebarWorkingClassifier.displayOrder(workingCandidates, previousIds: workingOrder)
        let workingOrderIds = workingThreads.map(\.id)
        let workingIds = Set(workingOrderIds)

        var allByProject: [String: [CodeThread]] = [:]
        var activeByProject: [String: [CodeThread]] = [:]
        allByProject.reserveCapacity(projects.count)
        activeByProject.reserveCapacity(projects.count)
        for thread in listedThreads {
            guard !hiddenFromProjects.contains(thread.id),
                  !workingIds.contains(thread.id),
                  let folderId = listedUnder[thread.projectId] else { continue }
            allByProject[folderId, default: []].append(thread)
            if thread.isActiveForTriage(now: now, activeScheduleIds: activeSchedules) {
                activeByProject[folderId, default: []].append(thread)
            }
        }

        var visibleProjectSections: [CodeSidebarVisibleProjectSection] = []
        visibleProjectSections.reserveCapacity(projects.count)
        var previousProjectExpanded = false
        for project in projects {
            let allThreads = allByProject[project.id] ?? []
            let activeThreads = activeByProject[project.id] ?? []
            let base: [CodeThread]
            if isSearching {
                if project.name.lowercased().contains(trimmedQuery) {
                    base = allThreads
                } else {
                    base = allThreads.filter { catalogMatchedIds.contains($0.id) || snippets[$0.id] != nil }
                }
            } else {
                base = activeThreads
            }
            let items = CodeThread.nestedByTriage(
                base,
                signals: signals,
                stickyThreadId: stickyTriageThreadId,
                stickyStatus: stickyTriageStatus
            )
            guard !isSearching || !items.isEmpty else { continue }
            var expanded = isSearching || !collapsedProjectIds.contains(project.id)
            if items.isEmpty { expanded = openedEmptyFolders.contains(project.id) }
            let topPadding = CGFloat(
                CodeSidebarProjectSpacing.topPadding(
                    isFirstVisible: visibleProjectSections.isEmpty,
                    previousProjectExpanded: previousProjectExpanded,
                    isTouchPlatform: false
                )
            )
            let summary = CodeProjectFolderSummary.summarize(activeThreads, signals: signals)
            visibleProjectSections.append(
                CodeSidebarVisibleProjectSection(
                    project: project,
                    summary: summary,
                    items: items,
                    expanded: expanded,
                    previousProjectExpanded: previousProjectExpanded,
                    topPadding: topPadding
                )
            )
            previousProjectExpanded = expanded
        }

        let snapshot = Snapshot(
            snippets: snippets,
            pinned: pinned,
            archivedSearchMatches: archivedSearchMatches,
            workingThreads: workingThreads,
            workingOrderIds: workingOrderIds,
            workingIds: workingIds,
            visibleProjectSections: visibleProjectSections,
            orderedProjectIds: visibleProjectSections.map(\.project.id),
            activeProjectKeys: Set(activeByProject.keys)
        )
        lastKey = key
        lastListedThreads = listedThreads
        lastArchivedThreads = archivedThreads
        cachedSnapshot = snapshot
        return snapshot
    }
}

/// Shared reference context hoisted once per sidebar update so per-row `ProjectFolderDropDelegate` values
/// do not copy `orderedProjectIds` or allocate closures for every row.
@MainActor
private final class FolderDragContext {
    var canReorder = false
    var orderedProjectIds: [String] = []
    var onCommit: (@MainActor @Sendable (String, Int) -> Void)?
}

/// Tracks the active drop slot and owning target row during a sidebar folder drag so transitions between adjacent
/// rows never clear the newer row's indicator.
private struct FolderDropState: Equatable {
    let insertionIndex: Int
    let ownerId: String
}

private struct FolderDragModifier<Preview: View>: ViewModifier {
    let enabled: Bool
    let payload: () -> NSItemProvider
    @ViewBuilder let preview: () -> Preview

    func body(content: Content) -> some View {
        if enabled {
            content.onDrag(payload, preview: preview)
        } else {
            content
        }
    }
}

private struct ProjectFolderDropDelegate: DropDelegate {
    let ownerId: String
    let sectionIndex: Int
    let headerMidpointY: CGFloat?
    let context: FolderDragContext
    @Binding var draggingProjectId: String?
    @Binding var dropState: FolderDropState?

    static let acceptedTypes: [UTType] = [.plainText]
    nonisolated static let payloadPrefix = "morph-folder:"

    private func resolveInsertionIndex(_ location: CGPoint) -> Int {
        if let headerMidpointY {
            return location.y < headerMidpointY ? sectionIndex : sectionIndex + 1
        }
        return sectionIndex + 1
    }

    func validateDrop(info: DropInfo) -> Bool {
        guard context.canReorder,
              info.hasItemsConforming(to: Self.acceptedTypes),
              let draggingProjectId else {
            return false
        }
        return context.orderedProjectIds.contains(draggingProjectId)
    }

    func dropEntered(info: DropInfo) {
        updateTarget(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard validateDrop(info: info) else {
            clearIfOwned()
            return DropProposal(operation: .forbidden)
        }
        updateTarget(info: info)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        clearIfOwned()
        let clearDragging = _draggingProjectId
        let clearDrop = _dropState
        Task { @MainActor in
            if NSEvent.pressedMouseButtons & 1 == 0 {
                clearDragging.wrappedValue = nil
                clearDrop.wrappedValue = nil
            }
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        let insertionIndex = resolveInsertionIndex(info.location)
        let orderedIds = context.orderedProjectIds
        let commit = context.onCommit
        if let sourceId = draggingProjectId {
            draggingProjectId = nil
            dropState = nil
            guard CodeProject.canReorder(current: orderedIds, moving: sourceId, toInsertionIndex: insertionIndex) else {
                return false
            }
            commit?(sourceId, insertionIndex)
            return true
        }
        dropState = nil
        guard let provider = info.itemProviders(for: Self.acceptedTypes).first else {
            return false
        }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let raw = object as? String,
                  raw.hasPrefix(Self.payloadPrefix) else { return }
            let sourceId = String(raw.dropFirst(Self.payloadPrefix.count))
            guard CodeProject.canReorder(current: orderedIds, moving: sourceId, toInsertionIndex: insertionIndex) else {
                return
            }
            Task { @MainActor in
                commit?(sourceId, insertionIndex)
            }
        }
        return true
    }

    private func updateTarget(info: DropInfo) {
        let orderedIds = context.orderedProjectIds
        guard let sourceId = draggingProjectId,
              orderedIds.contains(sourceId) else {
            clearIfOwned()
            return
        }
        let candidate = resolveInsertionIndex(info.location)
        if CodeProject.canReorder(current: orderedIds, moving: sourceId, toInsertionIndex: candidate) {
            let next = FolderDropState(insertionIndex: candidate, ownerId: ownerId)
            if dropState != next {
                dropState = next
            }
        } else {
            clearIfOwned()
        }
    }

    private func clearIfOwned() {
        if dropState?.ownerId == ownerId {
            dropState = nil
        }
    }
}

/// Only animate entries. A return (even during another start) must not reverse the
/// in-flight row across the sidebar while its destination is being reordered.
private struct WorkingSectionMotion: ViewModifier {
    let ids: Set<String>
    let order: [String]
    @Binding var previousOrder: [String]
    @Binding var transitioningThreadId: String?
    @Binding var clearTask: Task<Void, Never>?
    let searching: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let entering = ids.isStrictSuperset(of: Set(previousOrder))
        // A nil animation leaves an interrupted submit spring running additively.
        let motion: Animation = entering ? AnymorphMotion.submit : .smooth(duration: 0)
        content
            .animation(nil, value: searching)
            .animation(reduceMotion ? nil : motion, value: ids)
            .onChange(of: searching ? nil : ids, initial: true) { _, visibleIds in
                guard let visibleIds else { return }
                let previousSet = Set(previousOrder)
                if visibleIds.isStrictSuperset(of: previousSet) {
                    let added = visibleIds.subtracting(previousSet)
                    if let enteringId = added.first {
                        transitioningThreadId = enteringId
                        clearTask?.cancel()
                        clearTask = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(450))
                            guard !Task.isCancelled else { return }
                            if transitioningThreadId == enteringId {
                                transitioningThreadId = nil
                            }
                        }
                    }
                }
                if previousOrder != order { previousOrder = order }
            }
    }
}

/// The selected row stays opaque over intervening titles, then fades into the Working row or folded header.
private struct WorkingRowTransition: ViewModifier, Animatable {
    var animatableData: Double
    let id: String
    let motion: Namespace.ID
    let selected: Bool

    func body(content: Content) -> some View {
        content
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: AnymorphRadius.lg)
                        .fill(AnymorphColor.bgSidebar)
                        .opacity(min(1, animatableData * 8))
                }
            }
            .opacity(selected ? min(1, (1 - animatableData) * 5) : 1 - animatableData)
            .matchedGeometryEffect(id: id, in: motion, properties: .position, anchor: .top)
    }
}

private extension View {
    func sidebarRowTransition(reduceMotion: Bool) -> some View {
        transition(.morphSidebarRow(reduceMotion: reduceMotion))
    }

    func workingSessionSource(_ id: String, selected: Bool, isTransitioning: Bool, reduceMotion: Bool, in motion: Namespace.ID) -> some View {
        transition(
            isTransitioning
                ? .modifier(
                    active: WorkingRowTransition(animatableData: 1, id: id, motion: motion, selected: selected),
                    identity: WorkingRowTransition(animatableData: 0, id: id, motion: motion, selected: selected)
                )
                : .morphSidebarRow(reduceMotion: reduceMotion)
        )
        .zIndex(selected && isTransitioning ? 1 : 0)
    }

    /// A row of the sidebar's list as the sidebar draws it: its own insets, no separator and no system background.
    func sidebarListRow(leading: CGFloat = 8, top: CGFloat = 1, bottom: CGFloat = 1) -> some View {
        padding(EdgeInsets(top: top, leading: leading, bottom: bottom, trailing: 8))
    }
}

/// Frames a leading glyph to the height of a thread title's line (16pt on the Mac, larger with the iPhone's list type),
/// so a row that tops its leading view centers the glyph on the title line instead of between a title and its preview.
private struct CodeSidebarTitleLineSlot: ViewModifier {
    let width: CGFloat?
    @Environment(\.anymorphTextScale) private var textScale

    func body(content: Content) -> some View {
        content.frame(width: width, height: (16 * textScale).rounded(.down))
    }
}

extension View {
    /// A leading glyph's slot on a Code sidebar row: the icon column's width (or the glyph's own with `nil`) and the
    /// title line's height.
    func codeSidebarTitleLineSlot(width: CGFloat? = MorphCodeSidebarView.iconColumnWidth) -> some View {
        modifier(CodeSidebarTitleLineSlot(width: width))
    }
}

extension View {
    /// The rename and delete dialogs any part of Morph Code can ask for through the app state. Deleting a thread that
    /// works in its own Git worktree asks in a sheet that can also clean up the worktree and its branch.
    func morphCodeThreadDialogs(_ state: MorphAppState) -> some View {
        @Bindable var state = state
        let plainDelete = Binding<CodeThread?>(
            get: { state.codeThreadPendingDelete.flatMap { $0.hasLinkedWorktree ? nil : $0 } },
            set: { newValue in
                if let newValue {
                    state.codeThreadPendingDelete = newValue
                } else if state.codeThreadPendingDelete?.hasLinkedWorktree != true {
                    state.codeThreadPendingDelete = nil
                }
            }
        )
        let worktreeDelete = Binding<CodeThread?>(
            get: { state.codeThreadPendingDelete.flatMap { $0.hasLinkedWorktree ? $0 : nil } },
            set: { newValue in
                if let newValue {
                    state.codeThreadPendingDelete = newValue
                } else if state.codeThreadPendingDelete?.hasLinkedWorktree == true {
                    state.codeThreadPendingDelete = nil
                }
            }
        )
        return self
            .morphDialog(item: $state.codeThreadPendingRename) { thread in
                MorphDialogContent.renameCodeThread(thread, state: state)
            }
            .morphDialog(item: plainDelete) { thread in
                MorphDialogContent.deleteCodeThread(thread, state: state)
            }
            .sheet(item: worktreeDelete) { thread in
                CodeThreadWorktreeDeleteSheet(state: state, thread: thread)
            }
            .sheet(item: $state.codeThreadPendingDelegate) { thread in
                CodeThreadDelegateSheet(state: state, parentThread: thread)
            }
            .alert(
                L("Forget Personal Memory?"),
                isPresented: Binding(
                    get: { state.codeMemoryPendingForgetQuery != nil },
                    set: {
                        if !$0 {
                            state.codeMemoryPendingForgetQuery = nil
                            state.codeMemoryPendingForgetCandidates = []
                        }
                    }
                )
            ) {
                Button(L("Cancel"), role: .cancel) {
                    state.codeMemoryPendingForgetQuery = nil
                    state.codeMemoryPendingForgetCandidates = []
                }
                Button(L("Forget (%@)", state.codeMemoryPendingForgetCandidates.count), role: .destructive) {
                    Task { await state.confirmPendingForgetMemoryItems() }
                }
            } message: {
                let titles = state.codeMemoryPendingForgetCandidates.prefix(5).map { "• \($0.title)" }.joined(separator: "\n")
                Text(L("%2$@ memories matching '%1$@' will be forgotten:\n%3$@", state.codeMemoryPendingForgetQuery ?? "", state.codeMemoryPendingForgetCandidates.count, titles))
            }
    }
}

/// Monochrome PR & CI status pill shared between sidebar thread rows and thread headers.
struct CodeLinkedPRBadge: View {
    let pr: CodeLinkedPR
    var compact: Bool = false

    private var statusText: String {
        switch (pr.state ?? "open").lowercased() {
        case "merged": return L("Merged__v2")
        case "closed": return L("Closed")
        default:
            switch pr.checksState?.lowercased() {
            case "success", "passing", "passed": return L("Passed")
            case "failure", "failed", "error": return L("Failed")
            case "pending", "in_progress", "queued": return L("In Progress")
            default: return L("Open__v2")
            }
        }
    }

    private var iconName: String {
        switch (pr.state ?? "open").lowercased() {
        case "merged": return "checkmark.circle.fill"
        case "closed": return "xmark.circle"
        default:
            switch pr.checksState?.lowercased() {
            case "success", "passing", "passed": return "checkmark"
            case "failure", "failed", "error": return "exclamationmark.triangle"
            case "pending", "in_progress", "queued": return "clock"
            default: return "arrow.triangle.pull"
            }
        }
    }

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: iconName)
                .font(.system(size: compact ? 8 : 9, weight: .semibold))
            Text(compact ? "#\(pr.number)" : "#\(pr.number) · \(statusText)")
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary, monospaced: true)
                .lineLimit(1)
        }
        .foregroundStyle(AnymorphColor.fgSecondary)
        .padding(.horizontal, compact ? 5 : 7)
        .padding(.vertical, 2)
        .background(
            Capsule()
                .fill(AnymorphColor.bgSurface)
                .overlay(Capsule().strokeBorder(AnymorphColor.strokeLight, lineWidth: 1))
        )
        .help(L("PR #%1$@ · %2$@", pr.number, statusText))
    }
}

/// Sheet to delegate a focused sub-task to a child thread under `parentThread`.
private struct CodeThreadDelegateSheet: View {
    @Bindable var state: MorphAppState
    let parentThread: CodeThread
    @Environment(\.dismiss) private var dismiss
    @State private var prompt = ""
    @State private var useWorktree = false
    @State private var isSubmitting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Start Delegated Task"))
                    .anymorphText(.headline, weight: .strong, color: AnymorphColor.fgPrimary)
                Text(L("Creates a child thread under “%@” to run an independent task.", parentThread.title))
                    .anymorphText(.callout, weight: .base, color: AnymorphColor.fgSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            TextEditor(text: $prompt)
                .font(AnymorphFonts.font(.callout, weight: .base))
                .foregroundStyle(AnymorphColor.fgPrimary)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 96, maxHeight: 160)
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                        .fill(AnymorphColor.bgSurface)
                        .overlay(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous).strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
                )

            Toggle(L("Run in a separate Git Worktree"), isOn: $useWorktree)
                .toggleStyle(AnymorphSwitchStyle())
                .anymorphText(.callout, weight: .base, color: AnymorphColor.fgPrimary)

            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(L("Cancel")) { dismiss() }
                    .anymorphButton(size: .md, appearance: .secondary)
                    .keyboardShortcut(.cancelAction)
                Button(isSubmitting ? L("Starting…") : L("Start Delegation")) {
                    guard !isSubmitting else { return }
                    let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    isSubmitting = true
                    Task {
                        await state.delegateCodeTask(
                            parentThreadId: parentThread.id,
                            prompt: trimmed,
                            worktree: useWorktree,
                            model: state.selectedCodeModel,
                            effort: state.selectedCodeEffort.rawValue,
                            accessMode: state.selectedCodeAccessMode.rawValue
                        )
                        isSubmitting = false
                        dismiss()
                    }
                }
                .anymorphButton(size: .md, appearance: .solid)
                .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 440)
        .background(AnymorphColor.bgBase)
    }
}

private extension CodeThread {
    /// The thread works in a Git worktree of its own rather than the project's checkout.
    var hasLinkedWorktree: Bool {
        !(worktreePath ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Asks before deleting a thread that works in its own Git worktree, with the option to remove that worktree and
/// its branch too. Cleaning up is off by default: the worktree may hold changes that were never committed.
private struct CodeThreadWorktreeDeleteSheet: View {
    @Bindable var state: MorphAppState
    let thread: CodeThread
    @Environment(\.dismiss) private var dismiss
    @State private var cleansWorktree = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("Delete Thread?"))
                    .anymorphText(.headline, weight: .strong, color: AnymorphColor.fgPrimary)
                Text(!state.codeThreadBox(for: thread.id).hasLiveRun
                    ? L("The conversation and run history for “%@” will be deleted. This cannot be undone.", thread.title)
                    : L("The conversation and run history for “%@” will be deleted, and the active run will be stopped. This cannot be undone.", thread.title))
                    .anymorphText(.callout, weight: .base, color: AnymorphColor.fgSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L("Also remove the linked Git Worktree and branch"))
                        .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    Text([thread.branch, thread.worktreePath].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Text(L("If there are uncommitted changes, cleanup will be skipped and you’ll be notified."))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                }
                Spacer(minLength: 8)
                Toggle(L("Also remove the linked Git Worktree and branch"), isOn: $cleansWorktree)
                    .toggleStyle(AnymorphSwitchStyle())
                    .labelsHidden()
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous).fill(AnymorphColor.bgGrouped))

            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(L("Cancel")) { dismiss() }
                    .anymorphButton(size: .md, appearance: .secondary)
                    .keyboardShortcut(.cancelAction)
                Button(cleansWorktree ? L("Delete & Clean Up") : L("Remove")) {
                    confirm()
                }
                .anymorphButton(size: .md, appearance: .solid)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 440)
        .background(AnymorphColor.bgBase)
    }

    private func confirm() {
        let threadId = thread.id
        let projectId = thread.projectId
        let worktreePath = thread.worktreePath
        let branch = thread.branch
        let cleans = cleansWorktree
        dismiss()
        Task {
            await state.deleteCodeThread(id: threadId)
            if cleans, let worktreePath, !worktreePath.isEmpty {
                _ = await state.removeCodeWorktree(
                    projectId: projectId,
                    worktreePath: worktreePath,
                    branch: branch,
                    deleteBranch: !(branch ?? "").isEmpty
                )
            }
        }
    }
}

extension MorphDialogContent {
    /// Codex's rename dialog for a thread: the title selected in the field, saved on the thread's server, and the
    /// server's refusal under the field.
    @MainActor
    static func renameCodeThread(_ thread: CodeThread, state: MorphAppState) -> MorphDialogContent {
        MorphDialogContent(
            title: L("Rename Thread"),
            message: L("Keep it short and clear"),
            field: Field(text: thread.title, placeholder: L("Add title…"), accessibilityLabel: L("Thread Title")),
            confirmTitle: L("Save"),
            waitsForCompletion: true,
            failureMessage: L("Failed to save."),
            perform: { title in
                guard title != thread.title else { return }
                try await state.renameCodeThread(id: thread.id, title: title)
            },
            reportFailure: { error in
                state.showError(L("Failed to rename thread. %@", error.localizedDescription))
            }
        )
    }

    /// Asks before a thread's conversation and runs are deleted, and says when a running turn stops with it.
    @MainActor
    static func deleteCodeThread(_ thread: CodeThread, state: MorphAppState) -> MorphDialogContent {
        MorphDialogContent(
            title: L("Delete Thread?"),
            message: state.codeLiveRuns[thread.id] == nil
                ? L("The conversation and run history for “%@” will be deleted. This cannot be undone.", thread.title)
                : L("The conversation and run history for “%@” will be deleted, and the active run will be stopped. This cannot be undone.", thread.title),
            confirmTitle: L("Remove"),
            isDestructive: true
        ) { _ in
            await state.deleteCodeThread(id: thread.id)
        }
    }
}

