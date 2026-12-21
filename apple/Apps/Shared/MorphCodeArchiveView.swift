import SwiftUI
import MorphCore

/// Unified archive and snoozed drawer opened from the profile menu (`설정` → `보관함`) or `⌘K`.
/// Lists archived threads (including legacy settled threads) latest-first, plus a `나중에 보기` section whenever
/// snoozed threads exist, with search, 1-click restore, and delete.
struct MorphCodeArchiveView: View {
    @Bindable var state: MorphAppState
    /// Opens a thread once the archive has closed.
    var onOpenThread: (CodeThread) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            MorphCodeArchiveList(state: state, includesSnoozed: true, onOpenThread: onOpenThread)
                .navigationTitle(L("Archive"))
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L("Done")) { dismiss() }
                            .font(AnymorphFonts.font(.body, weight: .emphasis))
                    }
                }
        }
        .tint(AnymorphColor.fgPrimary)
        .frame(minWidth: 460, minHeight: 500)
        .morphDialogHost()
        // The sheet covers the main window's notice, so an unarchive's Undo shows over the sheet too.
        .morphNotices(state)
    }
}

/// Settings shows just archived sessions; the standalone archive also includes snoozed threads.
struct MorphCodeArchiveList: View {
    let state: MorphAppState
    let includesSnoozed: Bool
    let onOpenThread: (CodeThread) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var threadPendingDelete: CodeThread?

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func matchesQuery(_ thread: CodeThread, catalog: CodeCatalogIndex) -> Bool {
        guard !trimmedQuery.isEmpty else { return true }
        let proj = catalog.projectName(for: thread)?.lowercased() ?? ""
        return thread.title.lowercased().contains(trimmedQuery)
            || proj.contains(trimmedQuery)
            || (thread.branch?.lowercased().contains(trimmedQuery) ?? false)
    }

    var body: some View {
        let _ = state.snoozeClockTick
        let catalog = state.codeCatalogIndex
        let snoozed = includesSnoozed ? state.snoozedCodeThreads : []
        let hasAny = !state.archivedCodeThreads.isEmpty || !snoozed.isEmpty
        VStack(spacing: 0) {
            if hasAny {
                AnymorphTextField(L("Search archive"), text: $query, leadingSystemImage: "magnifyingglass", appearance: .filled)
                    .padding(.horizontal, includesSnoozed ? 12 : 0)
                    .padding(.top, includesSnoozed ? 8 : 0)
                    .padding(.bottom, 6)
            }
            content(archived: state.archivedCodeThreads.filter { matchesQuery($0, catalog: catalog) },
                    snoozed: snoozed.filter { matchesQuery($0, catalog: catalog) },
                    catalog: catalog,
                    hasAny: hasAny)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(AnymorphColor.bgBase)
        .morphDialog(item: $threadPendingDelete) { thread in
            MorphDialogContent.deleteCodeThread(thread, state: state)
        }
    }

    @ViewBuilder
    private func content(archived: [CodeThread], snoozed: [CodeThread], catalog: CodeCatalogIndex, hasAny: Bool) -> some View {
        if !hasAny {
            MorphEmptyState(symbol: "archivebox", title: L("No archived threads"),
                            detail: L("Archived threads appear here so you can find or unarchive them later."))
        } else if archived.isEmpty && snoozed.isEmpty {
            MorphEmptyState(symbol: "magnifyingglass", title: L("No matching threads"))
        } else {
            let listAnimToken = "\(archived.count)|\(snoozed.count)|\(archived.first?.id ?? "")|\(snoozed.first?.id ?? "")"
            List {
                if !snoozed.isEmpty {
                    sectionHeader(L("Snoozed"), count: snoozed.count)
                    ForEach(snoozed) { thread in
                        snoozedRow(thread, projectName: catalog.projectName(for: thread))
                    }
                }
                if !archived.isEmpty {
                    if !snoozed.isEmpty {
                        sectionHeader(L("Archived"), count: archived.count)
                    }
                    ForEach(archived) { thread in
                        archivedRow(thread, projectName: catalog.projectName(for: thread))
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 0)
            .animation(AnymorphMotion.base, value: listAnimToken)
        }
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
            Text("\(count)")
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, tabular: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 2)
        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    private func archivedRow(_ thread: CodeThread, projectName: String?) -> some View {
        let target = state.codeTarget(of: thread)
        let project = projectName
        return MorphSidebarRow(
            thread.title,
            threadId: thread.id,
            subtitle: [project, state.codeTargetLabel(target)].compactMap { $0 }.joined(separator: " · "),
            meta: MorphPalette.listTimeLabel(thread.archiveTimestamp ?? thread.updatedAt),
            action: { onOpenThread(thread) },
            leading: {
                Image(systemName: target.systemImage)
                    .symbolRenderingMode(.monochrome)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .frame(width: 18)
            },
            trailing: {
                Button {
                    restore(thread)
                } label: {
                    Image(systemName: "tray.and.arrow.up")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .help(L("Unarchive"))
                .accessibilityLabel(L("Unarchive"))
            }
        )
        .listRowInsets(EdgeInsets(top: 1, leading: 8, bottom: 1, trailing: 8))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button {
                restore(thread)
            } label: {
                Label(L("Revert"), systemImage: "tray.and.arrow.up")
            }
            .tint(AnymorphColor.swipePrimary)
            Button {
                threadPendingDelete = thread
            } label: {
                Label(L("Remove"), systemImage: "trash")
            }
            .tint(AnymorphColor.swipeSecondary)
        }
        .contextMenu {
            Button {
                restore(thread)
            } label: {
                Label(L("Unarchive"), systemImage: "tray.and.arrow.up")
            }
            Divider()
            Button(role: .destructive) {
                threadPendingDelete = thread
            } label: {
                Label(L("Remove"), systemImage: "trash")
            }
        }
    }

    private func snoozedRow(_ thread: CodeThread, projectName: String?) -> some View {
        let project = projectName
        let linkedSchedule = state.codeSchedule(id: thread.snoozedScheduleId)
        let untilLabel = (linkedSchedule?.nextRunAt ?? thread.snoozedUntil).flatMap { MorphCodeScheduledView.runTime($0) }
            ?? thread.snoozedUntil.map { MorphPalette.listTimeLabel($0) }
        let snoozeDetail: String
        if let schedule = linkedSchedule {
            if let untilLabel {
                snoozeDetail = L("%1$@ · runs “%2$@”", untilLabel, schedule.title)
            } else {
                snoozeDetail = L("Runs “%@”", schedule.title)
            }
        } else if thread.isIndefinitelySnoozed {
            snoozeDetail = L("Snoozed indefinitely.")
        } else {
            snoozeDetail = untilLabel.map { L("Snoozed until %@", $0) } ?? L("Snoozed")
        }
        return MorphSidebarRow(
            thread.title,
            threadId: thread.id,
            subtitle: [project, snoozeDetail].compactMap { $0 }.joined(separator: " · "),
            action: { onOpenThread(thread) },
            leading: {
                Image(systemName: linkedSchedule != nil ? "clock.badge.checkmark" : "moon.zzz")
                    .symbolRenderingMode(.monochrome)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .frame(width: 18)
            },
            trailing: {
                Button(L("Unsnooze")) {
                    unsnooze(thread)
                }
                .morphPill(.secondary)
            }
        )
        .listRowInsets(EdgeInsets(top: 1, leading: 8, bottom: 1, trailing: 8))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button {
                unsnooze(thread)
            } label: {
                Label(L("Unsnooze"), systemImage: "sun.max")
            }
            .tint(AnymorphColor.swipePrimary)
            Button {
                archiveFromSnooze(thread)
            } label: {
                Label(L("Archive__v2"), systemImage: "archivebox")
            }
            .tint(AnymorphColor.swipeSecondary)
        }
        .contextMenu {
            if let schedule = linkedSchedule {
                Button {
                    dismiss()
                    Task { await state.runCodeScheduleNow(schedule) }
                } label: {
                    Label(L("Run Now"), systemImage: "play")
                }
                Button {
                    dismiss()
                    state.editCodeSchedule(schedule)
                } label: {
                    Label(L("Edit Schedule"), systemImage: "clock")
                }
                Divider()
            } else {
                Button {
                    dismiss()
                    state.codeSmartSnoozeThread = thread
                } label: {
                    Label(L("Snooze…"), systemImage: "moon.zzz")
                }
            }
            Button {
                unsnooze(thread)
            } label: {
                Label(L("Unsnooze"), systemImage: "sun.max")
            }
            Button {
                archiveFromSnooze(thread)
            } label: {
                Label(L("Archive__v2"), systemImage: "archivebox")
            }
            Divider()
            Button(role: .destructive) {
                threadPendingDelete = thread
            } label: {
                Label(L("Remove"), systemImage: "trash")
            }
        }
    }

    private func restore(_ thread: CodeThread) {
        Task { await state.archiveCodeThread(id: thread.id, archived: false) }
    }

    private func unsnooze(_ thread: CodeThread) {
        Task { await state.snoozeCodeThread(id: thread.id, until: nil) }
    }

    private func archiveFromSnooze(_ thread: CodeThread) {
        Task { await state.archiveCodeThread(id: thread.id, archived: true) }
    }
}
