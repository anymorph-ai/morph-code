import SwiftUI
import MorphCore

// MARK: - Thread groups and the Working section (ENG-7627)
//
// Monochrome sidebar pieces: a collapsible Groups list of cross-repo threads, a collapsible Working list of threads
// that are busy on their own, and the thread menu that moves a thread between groups. Their thread rows open the same
// right-click menu as any other thread row (`MorphCodeThreadMenuItems`).

@MainActor
private func openCodeThread(_ thread: CodeThread, state: MorphAppState, onOpen: () -> Void) {
    state.prepareSelectCodeThread(thread)
    onOpen()
    Task { await state.selectCodeThread(thread, alreadyPrepared: true) }
}

@MainActor
private func codeProjectName(_ projectId: String, state: MorphAppState) -> String? {
    state.codeCatalogIndex.projectName(for: projectId)
}

/// A section header in the sidebar's caption style, with its count in quieter ink (as 다시보기 shows it) and a chevron.
private struct CodeSidebarDisclosureHeader<Trailing: View>: View {
    let title: String
    let count: Int?
    let isCollapsed: Bool
    let toggle: () -> Void
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 6) {
            Button(action: toggle) {
                HStack(spacing: 6) {
                    Text(title)
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                    if let count, count > 0 {
                        Text("\(count)")
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, tabular: true)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(isCollapsed ? L("Collapsed") : L("Expanded"))
            trailing()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }
}

/// The sidebar's Groups: each group folds on its own and lists its threads across repos.
struct MorphCodeThreadGroupsSection: View {
    @Bindable var state: MorphAppState
    var onOpen: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isCollapsed = false

    private static var isTouchPlatform: Bool {
        #if os(macOS)
        false
        #else
        true
        #endif
    }

    var body: some View {
        let groups = state.sortedCodeThreadGroups
        let catalog = state.codeCatalogIndex
        let metrics = CodeSidebarActionMetrics.resolve(isTouchPlatform: Self.isTouchPlatform)
        VStack(alignment: .leading, spacing: 1) {
            CodeSidebarDisclosureHeader(
                title: L("Groups"),
                count: nil,
                isCollapsed: isCollapsed,
                toggle: { withAnimation(.easeOut(duration: 0.15)) { isCollapsed.toggle() } }
            ) {
                Button {
                    state.codeThreadGroupNameRequest = CodeThreadGroupNameRequest()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: CGFloat(metrics.groupAddIconSize), weight: .regular))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                        .frame(width: CGFloat(metrics.groupAddButtonSize), height: CGFloat(metrics.groupAddButtonSize))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("New Group…"))
                .accessibilityLabel(L("New Group…"))
            }
            if !isCollapsed {
                ForEach(groups) { group in
                    let groupThreads = group.threadIds.compactMap { tid -> CodeThread? in
                        guard let thread = catalog.thread(id: tid),
                              !thread.isEffectivelyArchived,
                              !thread.isHiddenChild,
                              catalog.project(id: thread.projectId)?.isConversations != true else {
                            return nil
                        }
                        return thread
                    }
                    groupRows(group, threads: groupThreads)
                }
            }
        }
    }

    @ViewBuilder
    private func groupRows(_ group: CodeThreadGroup, threads: [CodeThread]) -> some View {
        // Laid out like a project folder: the folder in the icon column, the name on the threads' text line.
        Button {
            Task { await state.toggleCodeThreadGroupCollapsed(id: group.id) }
        } label: {
            HStack(spacing: 0) {
                MorphLucideIcon(group.collapsed ? .folder : .folderOpen, size: 15)
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .frame(width: MorphCodeSidebarView.iconColumnWidth)
                    .padding(.trailing, MorphCodeSidebarView.iconTextGap)
                    .accessibilityHidden(true)
                Text(group.name)
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(threads.count)")
                    .anymorphText(.caption, color: AnymorphColor.fgTertiary, tabular: true)
            }
            .padding(.leading, MorphCodeSidebarView.iconColumnLeading)
            .padding(.trailing, 10)
            .frame(height: CGFloat(CodeSidebarProjectSpacing.folderRowHeight(isTouchPlatform: Self.isTouchPlatform)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(group.collapsed ? L("Collapsed") : L("Expanded"))
        .contextMenu {
            Button {
                state.codeThreadGroupNameRequest = CodeThreadGroupNameRequest(groupId: group.id, initialName: group.name)
            } label: {
                Label(L("Rename Group…"), systemImage: "pencil")
            }
            Button(role: .destructive) {
                Task { await state.deleteCodeThreadGroup(id: group.id) }
            } label: {
                Label(L("Delete Group"), systemImage: "trash")
            }
        }
        if !group.collapsed {
            if threads.isEmpty {
                Text(L("No threads in this group"))
                    .anymorphText(.footnote, color: AnymorphColor.fgTertiary)
                    .padding(.leading, MorphCodeSidebarView.projectTextInset)
                    .padding(.vertical, 4)
                    #if os(macOS)
                    .transition(.morphSidebarRow(reduceMotion: reduceMotion))
                    #endif
            }
            ForEach(threads) { thread in
                CodeSidebarGroupThreadRowScope(
                    state: state,
                    thread: thread,
                    projectName: codeProjectName(thread.projectId, state: state),
                    onOpen: onOpen
                )
                #if os(macOS)
                .transition(.morphSidebarRow(reduceMotion: reduceMotion))
                #endif
            }
        }
    }
}

/// Threads that are busy on their own and need nothing from the member, folded away below the main list.
struct MorphCodeWorkingSection: View {
    @Bindable var state: MorphAppState
    let threads: [CodeThread]
    let motion: Namespace.ID
    var onOpen: () -> Void

    var body: some View {
        if !threads.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                CodeSidebarDisclosureHeader(
                    title: L("Working"),
                    count: threads.count,
                    isCollapsed: state.isCodeWorkingSectionCollapsed,
                    toggle: { withAnimation(.easeOut(duration: 0.15)) { state.isCodeWorkingSectionCollapsed.toggle() } }
                ) {
                    EmptyView()
                }
                .contextMenu {
                    Toggle(
                        L("Show Project Name"),
                        isOn: Binding(
                            get: { state.codeWorkingShowsProjectSubtitle },
                            set: { value in
                                withAnimation(.easeOut(duration: 0.15)) {
                                    state.codeWorkingShowsProjectSubtitle = value
                                }
                            }
                        )
                    )
                }
                #if os(macOS)
                // A folded section still gives each departing project row a destination.
                .background {
                    if state.isCodeWorkingSectionCollapsed {
                        ForEach(threads) { thread in
                            Color.clear
                                .matchedGeometryEffect(id: thread.id, in: motion, properties: .position, anchor: .top)
                        }
                    }
                }
                #endif
                if !state.isCodeWorkingSectionCollapsed {
                    ForEach(threads) { thread in
                        CodeSidebarWorkingThreadRowScope(
                            state: state,
                            thread: thread,
                            projectName: codeProjectName(thread.projectId, state: state),
                            motion: motion,
                            onOpen: onOpen
                        )
                        #if os(macOS)
                        .transition(.asymmetric(insertion: .identity, removal: .morphSidebarRowRemoval))
                        #endif
                    }
                }
            }
            #if os(macOS)
            .transition(.asymmetric(insertion: .identity, removal: .morphSidebarRowRemoval))
            #endif
        }
    }
}

/// Isolates per-row selection & live-run observation via `CodeThreadBox` and prewarms on hover.
private struct CodeSidebarGroupThreadRowScope: View {
    @Bindable var state: MorphAppState
    let thread: CodeThread
    let projectName: String?
    var onOpen: () -> Void

    var body: some View {
        #if os(macOS)
        let isTouchPlatform = false
        #else
        let isTouchPlatform = true
        #endif
        let box = state.codeThreadBox(for: thread.id)
        let isRunning = box.liveRun != nil
        let projectAppearance = state.codeProjectAppearance(forProjectId: thread.projectId)
        let dotColor = AnymorphColor.codeProjectColor(projectAppearance.color) ?? AnymorphColor.fgSecondary
        MorphSidebarRow(
            thread.title,
            threadId: thread.id,
            subtitle: projectName,
            isSelected: state.codeDestination == .threads && box.isSelected,
            verticalPadding: CGFloat(CodeSidebarProjectSpacing.threadRowVerticalPadding(isTouchPlatform: isTouchPlatform, hasSubtitle: !(projectName ?? "").isEmpty)),
            leadingAlignment: .top,
            compactSubtitle: isTouchPlatform,
            action: { openCodeThread(thread, state: state, onOpen: onOpen) },
            leading: { CodeSidebarStatusGlyph(isWorking: state.isCodeThreadWorking(thread), dotColor: dotColor) },
            trailing: { EmptyView() },
            subtitleLeading: {
                if projectName != nil {
                    CodeProjectIconView(appearance: projectAppearance, size: isTouchPlatform ? 11 : 12)
                }
            }
        )
        .onHover { isInside in
            if isInside {
                state.prewarmCodeThreadOnHover(thread.id)
            }
        }
        // The same actions as any thread row; Move to Group holds Remove from Group with this group checked.
        .contextMenu {
            MorphCodeThreadMenuItems(state: state, thread: thread, isRunning: isRunning)
        }
    }
}

/// Isolates per-row selection & live-run observation via `CodeThreadBox` in the Working section and prewarms on hover.
private struct CodeSidebarWorkingThreadRowScope: View {
    @Bindable var state: MorphAppState
    let thread: CodeThread
    let projectName: String?
    let motion: Namespace.ID
    var onOpen: () -> Void

    var body: some View {
        #if os(macOS)
        let isTouchPlatform = false
        #else
        let isTouchPlatform = true
        #endif
        let box = state.codeThreadBox(for: thread.id)
        let isRunning = box.liveRun != nil
        let projectAppearance = state.codeProjectAppearance(forProjectId: thread.projectId)
        let dotColor = AnymorphColor.codeProjectColor(projectAppearance.color) ?? AnymorphColor.fgSecondary
        let showsProjectSubtitle = state.codeWorkingShowsProjectSubtitle
        let displayedSubtitle = CodeSidebarWorkingRowPolicy.displayedSubtitle(
            projectName: projectName,
            showsProjectSubtitle: showsProjectSubtitle
        )
        let hoverTooltip = CodeSidebarWorkingRowPolicy.hoverTooltip(
            projectName: projectName,
            showsProjectSubtitle: showsProjectSubtitle
        )
        MorphSidebarRow(
            thread.title,
            threadId: thread.id,
            subtitle: displayedSubtitle,
            isSelected: state.codeDestination == .threads && box.isSelected,
            verticalPadding: CGFloat(CodeSidebarProjectSpacing.threadRowVerticalPadding(isTouchPlatform: isTouchPlatform, hasSubtitle: displayedSubtitle != nil)),
            leadingAlignment: .top,
            compactSubtitle: isTouchPlatform,
            action: { openCodeThread(thread, state: state, onOpen: onOpen) },
            leading: { CodeSidebarStatusGlyph(isWorking: true, dotColor: dotColor) },
            trailing: { EmptyView() }
        )
        .help(hoverTooltip ?? "")
        .accessibilityValue(hoverTooltip ?? "")
        .onHover { isInside in
            if isInside {
                state.prewarmCodeThreadOnHover(thread.id)
            }
        }
        // The same actions as any thread row, Stop Run first while its turn runs.
        .contextMenu {
            MorphCodeThreadMenuItems(state: state, thread: thread, isRunning: isRunning)
        }
        #if os(macOS)
        .matchedGeometryEffect(id: thread.id, in: motion, properties: .position, anchor: .top)
        #endif
    }
}

/// Morph's 2×2 pulsing dot matrix for a working thread; otherwise the icon column stays empty, as under a project.
private struct CodeSidebarStatusGlyph: View {
    let isWorking: Bool
    var dotColor: Color = AnymorphColor.fgPrimary

    var body: some View {
        Group {
            if isWorking {
                MorphAntigravityDots(dotSize: 2.5, spacing: 2.2, color: dotColor)
                    .frame(width: 14, height: 14)
            } else {
                Color.clear
                    .frame(width: 5, height: 5)
            }
        }
        // As tall as the title's line, so a top-aligned row centers the glyph on the title, not between two lines.
        .codeSidebarTitleLineSlot()
    }
}

/// The thread menu's group choices: move to a group, start a new one with the thread, or leave the current group. The
/// current group has the check, and a Mac shows its name on the row's trailing edge, iPhone and iPad under its title.
struct MorphCodeThreadGroupMenu: View {
    @Bindable var state: MorphAppState
    let thread: CodeThread

    var body: some View {
        let current = state.codeThreadGroup(for: thread.id)
        Menu {
            ForEach(state.sortedCodeThreadGroups) { group in
                Toggle(group.name, isOn: Binding(
                    get: { group.id == current?.id },
                    set: { isOn in
                        guard isOn, group.id != current?.id else { return }
                        Task { await state.assignCodeThread(thread.id, toGroup: group.id) }
                    }
                ))
            }
            if !state.codeThreadGroups.isEmpty {
                Divider()
            }
            Button {
                state.codeThreadGroupNameRequest = CodeThreadGroupNameRequest(initialThreadId: thread.id)
            } label: {
                Label(L("New Group…"), systemImage: "folder.badge.plus")
            }
            if let current {
                Button {
                    Task { await state.removeCodeThread(thread.id, fromGroup: current.id) }
                } label: {
                    Label(L("Remove from Group"), systemImage: "folder.badge.minus")
                }
            }
        } label: {
            Label(L("Move to Group"), systemImage: "folder")
            #if os(iOS)
            if let current {
                Text(current.name)
            }
            #endif
        }
        #if os(macOS)
        .badge(current.map { Text($0.name) })
        #endif
    }
}

extension View {
    /// Asks for a group's name when `state.codeThreadGroupNameRequest` is set: a new group or a rename.
    func codeThreadGroupNameDialog(state: MorphAppState) -> some View {
        @Bindable var state = state
        return morphDialog(item: $state.codeThreadGroupNameRequest) { request in
            let isRename = request.groupId != nil
            return MorphDialogContent(
                title: isRename ? L("Rename Group") : L("New Group"),
                field: .init(text: request.initialName, placeholder: L("Group name"), accessibilityLabel: L("Group name")),
                confirmTitle: isRename ? L("Rename") : L("Create"),
                perform: { name in
                    if let groupId = request.groupId {
                        await state.renameCodeThreadGroup(id: groupId, name: name)
                    } else {
                        await state.createCodeThreadGroup(name: name, initialThreadId: request.initialThreadId)
                    }
                }
            )
        }
    }
}
