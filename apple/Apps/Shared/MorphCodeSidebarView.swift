import SwiftUI
import MorphCore

/// Morph Code sidebar (macOS, iPad) and home list (iPhone): threads grouped by fixed user-ordered folder projects
/// (drag-and-drop reorderable), sorted inside each folder by triage priority (awaiting action → failed → completed →
/// running → calm idle), with folder update indicators, darker 2×2 running spinners, semantic status dots, and
/// 보관함 tucked inside the profile menu directly under 설정.
public struct MorphCodeSidebarView: View {
    @Bindable var state: MorphAppState
    var onOpen: () -> Void
    @Environment(\.openWindow) private var openWindow
    @State private var query = ""
    @State private var projectPendingDelete: CodeProject?
    /// Project id currently highlighted as a drag-and-drop reorder target.
    @State private var dropTargetProjectId: String?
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

    /// Threads that runs of a scheduled task made. They live in 예약됨; once their task is deleted they go back to
    /// their project.
    private var scheduledRunThreads: [CodeThread] {
        let scheduleIds = Set(state.codeSchedules.map(\.id))
        return state.listedCodeThreads.filter { thread in
            thread.scheduleId.map(scheduleIds.contains) ?? false
        }
    }

    /// The text around the first match in each thread's messages, from the local FTS5 index, while searching.
    private var messageSnippets: [String: String] {
        guard !trimmedQuery.isEmpty else { return [:] }
        var snippets: [String: String] = [:]
        for hit in state.codeSearchHits where hit.kind == "message" && snippets[hit.threadId] == nil {
            let clean = hit.snippet
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                snippets[hit.threadId] = clean
            }
        }
        return snippets
    }

    /// Active (non-archived, non-snoozed) threads under a folder project for summary indicators.
    private func activeProjectThreads(for project: CodeProject, listedUnder: [String: String], hiding hidden: Set<String>, now: Date) -> [CodeThread] {
        state.listedCodeThreads.filter {
            listedUnder[$0.projectId] == project.id
                && !hidden.contains($0.id)
                && $0.isActiveForTriage(now: now)
        }
    }

    /// A project's threads sorted by triage priority (awaiting action → failed → completed → running → calm idle),
    /// with delegated child threads nested under their parent.
    private func threads(for project: CodeProject, listedUnder: [String: String], hiding hidden: Set<String>, snippets: [String: String], now: Date) -> [CodeThreadListEntry] {
        let base: [CodeThread]
        if trimmedQuery.isEmpty {
            base = activeProjectThreads(for: project, listedUnder: listedUnder, hiding: hidden, now: now)
        } else {
            let all = state.listedCodeThreads.filter {
                listedUnder[$0.projectId] == project.id && !hidden.contains($0.id)
            }
            base = matchingQuery(all, groupName: project.name, snippets: snippets)
        }
        return CodeThread.nestedByTriage(
            base,
            signals: { state.codeThreadSignals(for: $0) },
            stickyThreadId: state.stickyTriageThreadId,
            stickyStatus: state.stickyTriageStatus
        )
    }

    /// Pinned threads from every project, listed together above the projects in triage priority order.
    private func pinnedThreads(_ pinnedSection: Set<String>, hiding runIds: Set<String>, snippets: [String: String], now: Date) -> [CodeThreadListEntry] {
        let pinned = state.listedCodeThreads.filter {
            pinnedSection.contains($0.id)
                && !runIds.contains($0.id)
                && (!trimmedQuery.isEmpty || $0.isActiveForTriage(now: now))
        }
        let names = Dictionary(state.codeProjects.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let trimmed = trimmedQuery
        let matched = trimmed.isEmpty ? pinned : pinned.filter { thread in
            !matchingQuery([thread], groupName: names[thread.projectId] ?? "", snippets: snippets).isEmpty
        }
        return CodeThread.nestedByTriage(
            matched,
            signals: { state.codeThreadSignals(for: $0) },
            stickyThreadId: state.stickyTriageThreadId,
            stickyStatus: state.stickyTriageStatus
        )
    }

    private func matchingQuery(_ threads: [CodeThread], groupName: String, snippets: [String: String]) -> [CodeThread] {
        let trimmed = trimmedQuery
        guard !trimmed.isEmpty else { return threads }
        return threads.filter {
            $0.title.lowercased().contains(trimmed)
                || groupName.lowercased().contains(trimmed)
                || $0.model.lowercased().contains(trimmed)
                || snippets[$0.id] != nil
        }
    }

    /// Count of archived threads matching the current sidebar search query (shown as a subtle link while searching).
    private func matchingArchivedCount(snippets: [String: String]) -> Int {
        guard !trimmedQuery.isEmpty else { return 0 }
        let names = Dictionary(state.codeProjects.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return state.archivedCodeThreads.filter { thread in
            !matchingQuery([thread], groupName: names[thread.projectId] ?? "", snippets: snippets).isEmpty
        }.count
    }

    private var archiveMenuBadgeCount: Int {
        state.archivedCodeThreads.count + state.snoozedCodeThreads.count
    }

    public var body: some View {
        VStack(spacing: 0) {
            if state.isCodeScheduledOpen {
                scheduledHeader
                scheduledList
                    .morphListTextSize()
            } else {
                HStack(spacing: 6) {
                    AnymorphTextField(L("Search threads…"), text: $query, leadingSystemImage: "magnifyingglass", appearance: .filled)
                    newThreadMenu
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 8)

                threadList
                    .morphListTextSize()
            }

            footer
                .morphListTextSize()
        }
        .background(AnymorphColor.bgSidebar.ignoresSafeArea())
        .onChange(of: query) { _, newValue in
            // Matches message bodies too, through the local FTS5 index, not only titles.
            state.runCodeFullTextSearch(query: newValue)
        }
        .onChange(of: state.isCommandPalettePresented) { _, isOpen in
            // ⌘K shares the search results; its own query is gone once it closes.
            if !isOpen {
                state.runCodeFullTextSearch(query: query)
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

    /// The new-thread button: a menu of the folder projects and 폴더 추가…, the way T3 Code's New thread in… lists
    /// them, then 로컬 CLI 세션 가져오기 for a Claude Code or Codex session already on this Mac. The new-thread screen
    /// opens in the project picked.
    private var newThreadMenu: some View {
        MorphDropdown(placement: .belowTrailing, width: 256, name: "code-new-thread") {
            MorphCodeProjectRows(state: state) { projectId in
                state.startNewCodeThread(projectId: projectId)
                onOpen()
            }
            MorphMenuDivider()
            MorphMenuItem(L("Import local CLI session"), subtitle: "Claude Code · Codex", icon: .symbol("square.and.arrow.down"), id: "import-cli-session") {
                state.isCLISessionImportSheetPresented = true
            }
        } label: {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(AnymorphColor.fgPrimary)
                .frame(width: 32, height: 32)
                .modifier(MorphComposerHoverPlate(cornerRadius: AnymorphRadius.xxxl))
        }
        .help(L("New Thread"))
        .accessibilityLabel(L("New Thread"))
    }

    /// A list, so rows take swipe actions and the phone's list pulls to refresh: the folder projects in fixed user
    /// order with triage-sorted threads inside each folder, less the runs 예약됨 keeps.
    private var threadList: some View {
        let _ = state.snoozeClockTick
        let now = Date()
        let runIds = Set(scheduledRunThreads.map(\.id))
        let listedUnder = state.codeListedProjectIds
        let snippets = messageSnippets
        let projectNames = Dictionary(state.codeProjects.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let pinnedSection = CodeThread.pinnedSectionIds(in: state.listedCodeThreads)
        let pinned = pinnedThreads(pinnedSection, hiding: runIds, snippets: snippets, now: now)
        let archivedSearchMatches = matchingArchivedCount(snippets: snippets)
        let listContent = Group {
            if !pinned.isEmpty {
                sectionCaption(L("Pinned"))
                    .sidebarListRow(top: 6)
                ForEach(pinned) { entry in
                    if entry.startsCalmGroup {
                        calmGroupDivider
                            .sidebarListRow(leading: 16, top: 4)
                    }
                    threadRow(
                        entry,
                        inMacProject: state.isLocalCodeProject(entry.thread.projectId),
                        snippets: snippets,
                        inPinnedSection: true,
                        projectName: projectNames[entry.thread.projectId]
                    )
                    .sidebarListRow(leading: 8)
                }
            }
            if projects.isEmpty {
                MorphSidebarRow(L("Add Folder"), action: { state.pickCodeFolder() }) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                        .frame(width: 18)
                }
                .sidebarListRow(top: 6)
            } else {
                ForEach(projects) { project in
                    projectRows(
                        project,
                        listedUnder: listedUnder,
                        hiding: runIds.union(pinnedSection),
                        snippets: snippets,
                        now: now
                    )
                }
            }
            if archivedSearchMatches > 0 {
                Button {
                    state.isCodeArchivePresented = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "archivebox")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AnymorphColor.fgTertiary)
                        Text(archivedSearchMatches == 1
                             ? L("Show 1 archived match")
                             : L("Show %@ archived matches", archivedSearchMatches))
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
        #if os(macOS)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                listContent
            }
            .padding(.bottom, 16)
        }
        .scrollIndicators(.never)
        .animation(AnymorphMotion.base, value: state.listedCodeThreads.map(\.id))
        .animation(AnymorphMotion.fast, value: projects.map(\.id))
        #else
        return List {
            listContent
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollIndicators(.never)
        .scrollDismissesKeyboard(.immediately)
        .contentMargins(.bottom, 16, for: .scrollContent)
        .environment(\.defaultMinListRowHeight, 0)
        .animation(AnymorphMotion.base, value: state.listedCodeThreads.map(\.id))
        .animation(AnymorphMotion.fast, value: projects.map(\.id))
        .refreshable {
            await state.refreshCodeState()
        }
        #endif
    }

    private var calmGroupDivider: some View {
        Rectangle()
            .fill(AnymorphColor.strokeLight)
            .frame(height: 1)
            .padding(.trailing, 8)
            .padding(.vertical, 3)
            .accessibilityHidden(true)
    }

    // MARK: - 예약됨

    /// 예약됨 above the account, where ChatGPT keeps Scheduled in its rail. It reads as open while a task or one of
    /// its runs is. Shows the highest-priority status indicator among its active runs.
    private var scheduledEntry: some View {
        let summary = CodeProjectFolderSummary.summarize(
            scheduledRunThreads,
            signals: { state.codeThreadSignals(for: $0) }
        )
        let status = summary.headerStatus(isExpanded: false)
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
                }
            }
        )
    }

    /// 예약됨's title over its list, with the way back to the projects.
    private var scheduledHeader: some View {
        HStack(spacing: 4) {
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
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    /// 예약됨's list, the way ChatGPT lists scheduled tasks: 새 작업, then the tasks that are on and the ones turned
    /// off.
    private var scheduledList: some View {
        let schedules = state.codeSchedules
        let active = schedules.filter(\.enabled)
        let paused = schedules.filter { !$0.enabled }
        let listContent = Group {
            MorphSidebarRow(L("New Thread__v3"), action: { state.editCodeSchedule() }) {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .frame(width: 18)
            } trailing: {
                EmptyView()
            }
            .sidebarListRow()
            if !active.isEmpty {
                sectionCaption(L("Active"))
                    .sidebarListRow(top: 10)
                ForEach(active) { schedule in
                    scheduleRow(schedule)
                        .sidebarListRow()
                }
            }
            if !paused.isEmpty {
                sectionCaption(L("Off__v2"))
                    .sidebarListRow(top: 10)
                ForEach(paused) { schedule in
                    scheduleRow(schedule)
                        .sidebarListRow()
                }
            }
        }
        #if os(macOS)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                listContent
            }
            .padding(.bottom, 16)
        }
        .scrollIndicators(.never)
        #else
        return List {
            listContent
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollIndicators(.never)
        .scrollDismissesKeyboard(.immediately)
        .contentMargins(.bottom, 16, for: .scrollContent)
        .environment(\.defaultMinListRowHeight, 0)
        .refreshable {
            await state.refreshCodeState()
        }
        #endif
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
            ? [MorphCodeScheduledView.runDay(schedule.nextRunAt), CodeScheduleCadence.shortLabel(for: schedule.rrule)]
            : [CodeScheduleCadence.label(for: schedule.rrule, timezone: schedule.timezone)]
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
    }

    private func sectionCaption(_ title: String) -> some View {
        Text(title)
            .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
            .padding(.horizontal, 10)
            .frame(height: 24)
    }

    @ViewBuilder
    private func projectRows(_ project: CodeProject, listedUnder: [String: String], hiding hidden: Set<String>, snippets: [String: String], now: Date) -> some View {
        let activeForSummary = activeProjectThreads(for: project, listedUnder: listedUnder, hiding: hidden, now: now)
        let summary = CodeProjectFolderSummary.summarize(
            activeForSummary,
            signals: { state.codeThreadSignals(for: $0) }
        )
        let items = threads(for: project, listedUnder: listedUnder, hiding: hidden, snippets: snippets, now: now)
        let onMac = state.isLocalCodeProject(project.id)
        let expanded = !trimmedQuery.isEmpty || !state.collapsedCodeProjectIds.contains(project.id)
        // While searching, show only projects with matching threads.
        if trimmedQuery.isEmpty || !items.isEmpty {
            projectHeader(project, expanded: expanded, summary: summary)
                .sidebarListRow(top: 6)
            if expanded {
                if items.isEmpty {
                    Text(L("No Threads"))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary)
                        // In line with the threads' titles.
                        .padding(.leading, 10)
                        .padding(.vertical, 3)
                        .sidebarListRow(leading: 16)
                } else {
                    ForEach(items) { entry in
                        if entry.startsCalmGroup {
                            calmGroupDivider
                                .sidebarListRow(leading: 24, top: 4)
                        }
                        threadRow(entry, inMacProject: onMac, snippets: snippets, inPinnedSection: false, projectName: nil)
                            .sidebarListRow(leading: 16)
                    }
                }
            }
        }
    }

    /// A project's folding row: its arrow, where its threads run, its name, a live folder update indicator,
    /// drag-and-drop reorder handle, and the button that opens a new thread in it.
    private func projectHeader(_ project: CodeProject, expanded: Bool, summary: CodeProjectFolderSummary) -> some View {
        let target = project.defaultTarget.running(onLocalBridge: state.isLocalCodeProject(project.id))
        let headerStatus = summary.headerStatus(isExpanded: expanded)
        let headerCount = summary.headerCount(isExpanded: expanded)
        let isDropTarget = dropTargetProjectId == project.id
        let projectIndex = projects.firstIndex(where: { $0.id == project.id })
        return HStack(spacing: 6) {
            Button {
                withAnimation(AnymorphMotion.fast) {
                    state.toggleCodeProjectCollapsed(project.id)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 10)
                    Image(systemName: target.systemImage)
                        .symbolRenderingMode(.monochrome)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                        // One width for the laptop and the cloud keeps project names in line.
                        .frame(width: 18)
                        .accessibilityLabel(state.codeTargetLabel(target))
                    Text(project.name)
                        .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let headerStatus {
                        folderStatusIndicator(status: headerStatus, count: headerCount)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)

            Button {
                startThread(in: project)
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.morphPlain)
            .help(L("New thread in %@", project.name))
            .accessibilityLabel(L("New thread in %@", project.name))
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                .fill(isDropTarget ? AnymorphColor.bgHover : Color.clear)
        )
        .overlay(alignment: .top) {
            if isDropTarget {
                Rectangle()
                    .fill(AnymorphColor.fgPrimary)
                    .frame(height: 2)
                    .padding(.horizontal, 8)
            }
        }
        .draggable(project.id) {
            HStack(spacing: 6) {
                Image(systemName: target.systemImage)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                Text(project.name)
                    .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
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
        .dropDestination(for: String.self) { items, _ in
            guard let sourceId = items.first,
                  sourceId != project.id,
                  projects.contains(where: { $0.id == sourceId }) else {
                dropTargetProjectId = nil
                return false
            }
            withAnimation(AnymorphMotion.fast) {
                state.reorderCodeProject(moving: sourceId, to: project.id)
            }
            dropTargetProjectId = nil
            return true
        } isTargeted: { targeted in
            if targeted {
                dropTargetProjectId = project.id
            } else if dropTargetProjectId == project.id {
                dropTargetProjectId = nil
            }
        }
        .contextMenu {
            Button {
                startThread(in: project)
            } label: {
                Label(L("New Thread"), systemImage: "square.and.pencil")
            }
            if let idx = projectIndex, projects.count > 1 {
                Divider()
                if idx > 0 {
                    Button {
                        withAnimation(AnymorphMotion.fast) {
                            state.reorderCodeProject(moving: project.id, to: projects[idx - 1].id)
                        }
                    } label: {
                        Label(L("Move Up__v2"), systemImage: "arrow.up")
                    }
                }
                if idx + 1 < projects.count {
                    Button {
                        withAnimation(AnymorphMotion.fast) {
                            state.reorderCodeProject(moving: project.id, to: projects[idx + 1].id)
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
        #if os(iOS)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                projectPendingDelete = project
            } label: {
                Label(L("Remove"), systemImage: "trash")
            }
            .tint(AnymorphColor.swipeSecondary)
        }
        #endif
    }

    @ViewBuilder
    private func folderStatusIndicator(status: CodeThreadVisualStatus, count: Int) -> some View {
        HStack(spacing: 4) {
            if status == .running {
                MorphRunningDots(dotSize: 2.2, spacing: 1.8)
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

    /// A thread's row. Always a single clean line inside project folders (status reads from the colored dot or
    /// 4-dot spinner, with full status detail in the tooltip and VoiceOver). Shows a second line only for the
    /// project name inside 고정됨 or a matched message snippet while searching.
    private func threadRow(_ entry: CodeThreadListEntry, inMacProject: Bool, snippets: [String: String], inPinnedSection: Bool, projectName: String?) -> some View {
        let thread = entry.thread
        let run = state.codeLiveRuns[thread.id]
        let unread = thread.unreadCount > 0
        let target = state.codeTarget(of: thread)
        let detailParts = [
            CodeModelOption.displayName(for: thread.model, dynamic: state.availableCodeModels(forThreadId: thread.id)),
            thread.branch,
            state.codeTargetLabel(target),
            MorphPalette.listTimeLabel(thread.updatedAt),
        ].compactMap { $0 }.filter { !$0.isEmpty }
        let snippet: String? = trimmedQuery.isEmpty || thread.title.lowercased().contains(trimmedQuery)
            ? nil
            : snippets[thread.id]

        return CodeThreadRow(
            thread: thread,
            run: run,
            visualStatus: state.codeVisualStatus(of: thread),
            hasPendingQuestion: run?.question != nil || !(state.pendingCodeQuestionsByThread[thread.id] ?? []).isEmpty,
            detailParts: detailParts,
            isSelected: state.codeDestination == .threads && state.selectedCodeThreadId == thread.id,
            showsCloud: inMacProject && target == .cloud,
            showsPin: inPinnedSection && thread.isPinned,
            isNested: entry.depth > 0,
            projectName: inPinnedSection ? projectName : nil,
            searchSnippet: snippet,
            onArchive: { archive(thread) }
        ) {
            // Prepare selection & hydrate cached messages synchronously before onOpen() to eliminate blank flashes.
            state.prepareSelectCodeThread(thread)
            onOpen()
            Task { await state.selectCodeThread(thread, alreadyPrepared: true) }
        }
        .padding(.leading, CGFloat(entry.depth) * 14)
        .contextMenu {
            if run != nil {
                Button {
                    Task { await state.cancelCodeTurn(threadId: thread.id) }
                } label: {
                    Label(L("Stop Run"), systemImage: "stop.circle")
                }
            }
            Button {
                Task { await state.toggleCodeThreadPinned(id: thread.id) }
            } label: {
                Label(thread.isPinned ? L("Unpin") : L("Pin"), systemImage: thread.isPinned ? "pin.slash" : "pin")
            }
            Menu {
                Button(L("In 1 Hour")) {
                    Task { await state.snoozeCodeThread(id: thread.id, until: MorphAppState.snoozeOneHourISO()) }
                }
                Button(L("Tomorrow at 9:00 AM")) {
                    Task { await state.snoozeCodeThread(id: thread.id, until: MorphAppState.snoozeTomorrowMorningISO()) }
                }
                if thread.isSnoozed() {
                    Divider()
                    Button(L("Unsnooze")) {
                        Task { await state.snoozeCodeThread(id: thread.id, until: nil) }
                    }
                }
            } label: {
                Label(L("Snoozed"), systemImage: "moon.zzz")
            }
            #if os(macOS)
            Button {
                openWindow(id: "code-thread", value: thread.id)
            } label: {
                Label(L("Open in New Window"), systemImage: "macwindow.badge.plus")
            }
            #endif
            Divider()
            Button {
                state.codeThreadPendingRename = thread
            } label: {
                Label(L("Rename…"), systemImage: "pencil")
            }
            Button {
                Task { await state.regenerateCodeThreadTitle(id: thread.id) }
            } label: {
                Label(L("Regenerate Title"), systemImage: "sparkles")
            }
            Button {
                state.codeThreadPendingDelegate = thread
            } label: {
                Label(L("Start Delegated Task…"), systemImage: "arrow.triangle.branch")
            }
            Button {
                Task { await state.setCodeThreadUnread(id: thread.id, unread: !unread) }
            } label: {
                Label(unread ? L("Mark as Read") : L("Mark as Unread"), systemImage: unread ? "envelope.open" : "envelope.badge")
            }
            Button {
                state.editCodeSchedule(threadId: thread.id)
            } label: {
                Label(L("Schedule in This Thread…"), systemImage: "clock")
            }
            Button {
                archive(thread)
            } label: {
                Label(thread.isEffectivelyArchived ? L("Unarchive") : L("Archive__v2"), systemImage: thread.isEffectivelyArchived ? "tray.and.arrow.up" : "archivebox")
            }
            Divider()
            Button(role: .destructive) {
                state.codeThreadPendingDelete = thread
            } label: {
                Label(L("Remove"), systemImage: "trash")
            }
        }
        #if os(iOS)
        // Mail's swipes: a full swipe to the left archives, and delete asks first. A swipe to the right marks it read.
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button {
                archive(thread)
            } label: {
                Label(L("Archive__v2"), systemImage: "archivebox")
            }
            .tint(AnymorphColor.swipePrimary)
            Button {
                state.codeThreadPendingDelete = thread
            } label: {
                Label(L("Remove"), systemImage: "trash")
            }
            .tint(AnymorphColor.swipeSecondary)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                Task { await state.setCodeThreadUnread(id: thread.id, unread: !unread) }
            } label: {
                Label(unread ? L("Read__v2") : L("Unread"), systemImage: unread ? "envelope.open" : "envelope.badge")
            }
            .tint(AnymorphColor.swipeSecondary)
            Button {
                Task { await state.toggleCodeThreadPinned(id: thread.id) }
            } label: {
                Label(thread.isPinned ? L("Unpin") : L("Pin"), systemImage: thread.isPinned ? "pin.slash" : "pin")
            }
            .tint(AnymorphColor.swipePrimary)
        }
        #endif
    }

    private func archive(_ thread: CodeThread) {
        Task { await state.archiveCodeThread(id: thread.id, archived: !thread.isEffectivelyArchived) }
    }

    private func openArchivedThread() {
        guard let thread = archivedThreadToOpen else { return }
        archivedThreadToOpen = nil
        state.prepareSelectCodeThread(thread)
        onOpen()
        Task { await state.selectCodeThread(thread) }
    }

    private var footer: some View {
        VStack(spacing: 2) {
            AnymorphDivider()
                .padding(.bottom, 4)

            scheduledEntry

            MorphDropdown(placement: .aboveLeading, width: 236, name: "code-settings") {
                MorphMenuItem("Settings", icon: .symbol("gearshape"), trailing: "⌘,") {
                    state.openSettings(.general)
                }
                MorphMenuItem(
                    L("Archive"),
                    icon: .symbol("archivebox"),
                    trailing: archiveMenuBadgeCount > 0 ? "\(archiveMenuBadgeCount)" : nil
                ) {
                    state.isCodeArchivePresented = true
                }
                MorphMenuItem("Providers & Keys", icon: .symbol("key")) {
                    state.openSettings(.providers)
                }
                MorphMenuItem(L("Harness & MCP"), icon: .symbol("wrench.and.screwdriver")) {
                    state.openSettings(.harness)
                }
                MorphMenuItem(L("Refresh"), icon: .symbol("arrow.triangle.2.circlepath"), trailing: "⌘R") {
                    Task { await state.syncNow(userInitiated: true) }
                }
                MorphMenuDivider()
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
            .accessibilityLabel(L("Settings and local daemon"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
    }
}

/// A thread in the sidebar by its title, under a project row that shows where its threads run.
/// Keeps rows single-line with semantic status dots (amber = awaiting action, red = failed unread, green = completed
/// unread) or the darker 2×2 animated dot matrix (`MorphRunningDots`) while running; status words live in tooltips
/// and accessibility labels rather than bloating row height.
private struct CodeThreadRow: View {
    let thread: CodeThread
    /// The thread's running turn. The row reads its activity itself, so a step of the turn redraws this row alone.
    let run: CodeLiveRun?
    let visualStatus: CodeThreadVisualStatus
    let hasPendingQuestion: Bool
    /// What the tooltip lists after the status: model, branch, where it runs and when it last changed.
    let detailParts: [String]
    let isSelected: Bool
    let showsCloud: Bool
    /// A pin before the trailing marks, on a pinned thread in the 고정됨 section.
    var showsPin: Bool = false
    /// An arrow before the title, for a delegated thread listed under the thread it was delegated from.
    var isNested: Bool = false
    /// Project name shown in subtitle when the row lives in the top 고정됨 section.
    var projectName: String? = nil
    /// The matching text from the thread's messages while the sidebar search found it there.
    var searchSnippet: String? = nil
    let onArchive: () -> Void
    let action: () -> Void
    #if os(macOS)
    @State private var isHovered = false
    #endif

    private var subtitle: String? {
        let parts = [projectName, searchSnippet].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The status the tooltip and VoiceOver read, such as the running turn's current step.
    private var statusDescription: String? {
        if let run {
            if run.isCancelling { return L("Stopping") }
            if hasPendingQuestion { return L("Waiting for Reply") }
            if run.approval != nil || visualStatus == .awaitingAction {
                return L("Approval required")
            }
            let activity = run.activity.trimmingCharacters(in: .whitespacesAndNewlines)
            let queueCount = thread.queue?.count ?? 0
            let base = activity.isEmpty ? L("Running") : activity
            return queueCount > 0 ? L("%1$@ · %2$@ queued", base, queueCount) : base
        }
        switch visualStatus {
        case .awaitingAction:
            if hasPendingQuestion { return L("Input required") }
            return L("Approval required")
        case .failed:
            return L("Failed__v2")
        case .completedUnread:
            return L("Completed__v2")
        case .running:
            return L("Running")
        case .idle:
            return thread.status == "error" ? L("Last Run Failed") : nil
        }
    }

    var body: some View {
        let isRunning = run != nil
        let status = statusDescription
        #if os(macOS)
        let trailingAccessory = CodeThreadTrailingAccessory.resolve(
            visualStatus: visualStatus,
            isRunning: isRunning,
            isHovered: isHovered,
            allowsQuickArchive: true
        )
        #else
        let trailingAccessory = CodeThreadTrailingAccessory.resolve(
            visualStatus: visualStatus,
            isRunning: isRunning,
            isHovered: false,
            allowsQuickArchive: false
        )
        #endif
        #if os(macOS)
        let rowExternalHover: Bool? = isHovered
        #else
        let rowExternalHover: Bool? = nil
        #endif
        MorphSidebarRow(
            thread.title,
            subtitle: subtitle,
            meta: nil,
            isSelected: isSelected,
            externalHover: rowExternalHover,
            action: action,
            leading: {
                if isNested {
                    Image(systemName: "arrow.turn.down.right")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgQuaternary)
                }
            },
            trailing: {
                if let pr = thread.primaryLinkedPR {
                    CodeLinkedPRBadge(pr: pr, compact: true)
                }
                if thread.isSnoozed() {
                    Image(systemName: "moon.zzz")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
                        .accessibilityLabel(L("Snoozed__v2"))
                }
                if showsPin {
                    Self.pinMark
                }
                if showsCloud {
                    Self.cloudMark
                }
                switch trailingAccessory {
                case .quickActions(_, let archive):
                    if archive {
                        Self.quickArchiveButton(action: onArchive)
                    }
                case .statusDot(let status):
                    Self.statusDot(status)
                case .spinner, .connecting, .syncing:
                    Self.spinner
                case .none:
                    EmptyView()
                }
            }
        )
        .accessibilityValue(status ?? "")
        .help(([status].compactMap { $0 } + detailParts).joined(separator: " · "))
        #if os(macOS)
        .onHover { isInside in
            if isHovered != isInside {
                isHovered = isInside
            }
        }
        #endif
    }

    /// Hover-only quick archive button kept inside a 12pt-tall layout slot so showing it never grows the
    /// single-line row height or shifts sibling rows, while its overlay keeps a generous 20×20pt hit target.
    static func quickArchiveButton(action: @escaping () -> Void) -> some View {
        Color.clear
            .frame(width: 14, height: 12)
            .overlay {
                QuickArchiveButton(action: action)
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
                            .fill(hovered ? AnymorphColor.bgSelected : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
            .onHover { hovered = $0 }
            .help(L("Archive (⌘E)"))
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

    /// The cloud on the title's line of a cloud thread listed under a Mac project.
    static var cloudMark: some View {
        Image(systemName: "cloud")
            .symbolRenderingMode(.monochrome)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(AnymorphColor.fgTertiary)
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
            .accessibilityLabel(L("Cloud"))
    }

    /// 2×2 pulsing dot matrix on the title's line while a turn runs.
    static var spinner: some View {
        MorphRunningDots(dotSize: 2.5, spacing: 2.2)
            .frame(width: 14, height: 14)
            // Centers it on the title's capitals, which stand about 9 points above the line it shares.
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
    }

    /// Semantic status dot on the title's line (amber = awaiting action, red = failed, green = completed).
    static func statusDot(_ status: CodeThreadVisualStatus) -> some View {
        MorphCodeStatusDot(status, size: 7)
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
    }
}

private extension View {
    /// A row of the sidebar's list as the sidebar draws it: its own insets, no separator and no system background.
    /// On macOS the sidebar uses `ScrollView + LazyVStack` directly (avoiding `NSTableView` cell-hosting overhead);
    /// on iOS it keeps `List` for native swipe actions and pull-to-refresh.
    func sidebarListRow(leading: CGFloat = 8, top: CGFloat = 1) -> some View {
        #if os(macOS)
        return padding(EdgeInsets(top: top, leading: leading, bottom: 1, trailing: 8))
        #else
        return listRowInsets(EdgeInsets(top: top, leading: leading, bottom: 1, trailing: 8))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        #endif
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
                    #if os(iOS)
                    .presentationDetents([.medium])
                    .presentationDragIndicator(.visible)
                    #endif
            }
            .sheet(item: $state.codeThreadPendingDelegate) { thread in
                CodeThreadDelegateSheet(state: state, parentThread: thread)
                    #if os(iOS)
                    .presentationDetents([.medium])
                    .presentationDragIndicator(.visible)
                    #endif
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
        #if os(macOS)
        .frame(width: 440)
        #endif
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
                Text(state.codeLiveRuns[thread.id] == nil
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
        #if os(macOS)
        .frame(width: 440)
        #endif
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
